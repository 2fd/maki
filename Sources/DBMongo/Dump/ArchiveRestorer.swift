import DBCore
import DBLanguage
import Foundation

/// Puts an archive in a database: collections with their documents in the order of the file, then indexes, then views.
///
/// Nothing can be undone, so the whole file is checked first, a collection is dropped only when its turn comes, and an error says how far
/// it got.
struct ArchiveRestorer {
    private enum Phase { case checking, documents, indexes, views }

    /// What happened with one collection.
    private struct Outcome {
        var isPrepared = false
        /// The database had it, and it stays as it was with more documents.
        var isExtended = false
        /// What the database had is gone, or it may be.
        var wasDropped = false
        var isComplete = false
        /// The definition of the archive completed with the one that the database has, when the collection is going to be replaced.
        var keptDefinition: CollectionDefinition?
        /// This restore created the collection with validation rules. See `prepare`.
        var bypassesValidation = false
        /// The buckets of a time series were once refused for this. See `insert`.
        var takesMixedBuckets = false
        var duplicates = 0
        var invalid = 0
        var firstInvalid: String?
    }

    private let input: DumpReader
    private let plan: RestorePlan
    private let database: String
    private let isGenuine: Bool
    private let isRouter: Bool
    private let options: RestoreOptions
    private let operation: MongoLink.Operation
    private let progress: DumpProgressHandler

    private var version = ServerVersion(buildInfo: [:], isGenuine: false)
    private var keepsEmptyTimestamps = false
    private var existing: [ExactName: CollectionCatalog.Entry] = [:]

    private var phase = Phase.checking
    /// From the first command that writes, whatever its answer is.
    private var hasChanges = false
    private var current: String?
    private var outcomes: [Outcome]
    private var inserted = 0
    private var createdViews = 0
    private var addedTo: [String] = []
    /// Created without what the archive does not say about them.
    private var undefined: [String] = []
    /// Replaced, and nobody knows if they had a shard key.
    private var maybeSharded: [String] = []
    private var unconfirmed: String?
    private var warnings: WarningList

    init(_ input: DumpReader, into database: String, product: String, isRouter: Bool, options: RestoreOptions, operation: MongoLink.Operation,
         progress: @escaping DumpProgressHandler) throws {
        self.input = input
        self.database = database
        self.options = options
        self.operation = operation
        self.progress = progress
        self.isRouter = isRouter
        isGenuine = product.hasPrefix("MongoDB")
        plan = try RestorePlan(try ArchiveReader(input))
        warnings = WarningList(plan.omissions.knownWarnings + plan.warnings)
        outcomes = Array(repeating: Outcome(), count: plan.items.count)
    }

    mutating func run() async throws -> DumpReport {
        do {
            try await check()
            try await lookAtTheDatabase()
            phase = .documents
            try await restoreDocuments()
            phase = .indexes
            try await createIndexes()
            phase = .views
            try await createViews()
        } catch {
            throw explained(error)
        }
        report(offset: input.size)
        warnAboutDocuments()
        return DumpReport(objects: completeCollections + createdViews, items: inserted, bytes: input.size, warnings: warnings.all)
    }

    // MARK: Before the first change

    /// Reads the whole file, so that a damaged one changes nothing.
    private func check() async throws {
        progress(DumpProgress(current: "Checking the file", totalObjects: total, totalBytes: input.size))
        var archive = try ArchiveReader(input)
        while let event = try archive.next() {
            try await operation.checkInterruption()
            if case .documents(let position, _) = event, let item = plan.items[position], item.kind == .view {
                throw ArchiveFormat.damaged("the view “\(item.name)” has documents of its own")
            }
        }
    }

    private mutating func lookAtTheDatabase() async throws {
        version = ServerVersion(buildInfo: try await operation.call(["buildInfo": 1], database: "admin", .first, .harmless), isGenuine: isGenuine)
        keepsEmptyTimestamps = version.keepsEmptyTimestamps
        let entries = try await CollectionCatalog(operation: operation, database: database).names()
        existing = Dictionary(entries.map { (ExactName($0.name), $0) }) { first, _ in first }
        guard !options.replacesExisting else { return try await lookAtWhatIsReplaced() }
        // Its buckets only make sense with the options that they were made for. `mongorestore` refuses it too.
        let conflicts = plan.items.compactMap(\.self).filter { $0.kind == .timeSeries && existing[ExactName($0.name)] != nil }.map(\.name)
        guard conflicts.isEmpty else {
            throw DBError.unsupported("The database already has \(quotedList(conflicts)), and nothing can be added to a time series from an archive. "
                + "Restore it with the option to replace what exists.")
        }
    }

    /// Finds out what would be lost with the collections that are going to be dropped, while there is still time to refuse.
    private mutating func lookAtWhatIsReplaced() async throws {
        let catalog = CollectionCatalog(operation: operation, database: database)
        var entries: [ExactName: CollectionCatalog.Entry]?, sharded: [String] = []
        for (position, item) in plan.items.enumerated() {
            guard let item, item.name != RestorePlan.storedFunctions, let present = existing[ExactName(item.name)], present.kind != .view else { continue }
            if isRouter {
                switch try await catalog.isSharded(item.name) {
                case true?: sharded.append(item.name)
                case false?: break
                case nil: maybeSharded.append(item.name)
                }
            }
            let definition = try item.definition()
            guard definition?.isComplete != true else { continue }
            if entries == nil { entries = Dictionary(try await catalog.entries().entries.map { (ExactName($0.name), $0) }) { first, _ in first } }
            guard let entry = entries?[ExactName(item.name)] else { continue }
            guard let options = entry.options, let indexes = try await catalog.indexes(of: entry) else {
                throw DBError.unsupported("The archive does not have the whole definition of “\(item.name)”, and this user cannot read it in the database "
                    + "to create the collection again.")
            }
            let current = CollectionDefinition(options: options, indexes: indexes)
            guard !current.isEncrypted else {
                throw DBError.unsupported("“\(item.name)” uses Queryable Encryption, and servers refuse the documents of a copy in such a collection.")
            }
            outcomes[position].keptDefinition = definition?.completed(by: current) ?? current
        }
        guard sharded.isEmpty else {
            throw DBError.unsupported("Replacing \(quotedList(sharded)) would drop the shard key, and put all the documents in one shard. To keep it, "
                + "delete the documents and restore without replacing what exists. To go on without it, drop the collection first.")
        }
    }

    // MARK: Documents

    private mutating func restoreDocuments() async throws {
        var archive = try ArchiveReader(input)
        while let event = try archive.next() {
            try await operation.checkInterruption()
            let position = switch event { case .documents(let position, _), .end(let position): position }
            guard let item = plan.items[position], item.kind != .view else { continue }
            if current != item.name {
                current = item.name
                report(offset: archive.offset)
            }
            if !outcomes[position].isPrepared { try await prepare(item, at: position) }
            switch event {
            case .documents(_, let documents): try await insert(documents, into: item, at: position)
            case .end: outcomes[position].isComplete = true
            }
            report(offset: archive.offset)
        }
        current = nil
    }

    /// Drops and creates the collection, as the options say.
    private mutating func prepare(_ item: RestorePlan.Item, at position: Int) async throws {
        var definition = try outcomes[position].keptDefinition ?? item.definition()
        let isPresent = existing[ExactName(item.name)] != nil
        // The server does not let anybody drop the ones of its own.
        if isPresent, options.replacesExisting, item.name != RestorePlan.storedFunctions {
            outcomes[position].wasDropped = true
            hasChanges = true
            try await drop(item.name)
        } else if isPresent {
            outcomes[position].isExtended = true
            addedTo.append(item.name)
            definition = nil
        }
        if definition?.isComplete != true, item.name != RestorePlan.storedFunctions, !isPresent || outcomes[position].wasDropped { undefined.append(item.name) }
        hasChanges = true
        outcomes[position].isPrepared = true
        // Without a definition, the first document creates it.
        guard let definition else { return }
        do {
            _ = try await operation.call(definition.creation(of: item.name), database: database, .first, .counted)
            // Rules only apply to what is written after them, so the copied collection could have documents that do not meet them. If the one
            // that had them was just dropped, refusing them here would lose them.
            outcomes[position].bypassesValidation = definition.kind == .collection && definition.options?["validator"] != nil
        } catch let failure as ServerFailure where failure.code == ServerFailure.Code.namespaceExists {
            // Somebody else created it meanwhile.
            outcomes[position].isExtended = true
            addedTo.append(item.name)
        }
    }

    private func drop(_ name: String) async throws {
        do {
            _ = try await operation.call(["drop": .string(name)], database: database, .first, .counted)
        } catch let failure as ServerFailure where failure.code == ServerFailure.Code.namespaceNotFound {
            // Somebody else dropped it meanwhile.
        }
    }

    private mutating func insert(_ documents: RawDocuments, into item: RestorePlan.Item, at position: Int) async throws {
        let hasBucketCollection = item.kind == .timeSeries && !version.hasRawData
        var command: MongoDocument = ["insert": .string(hasBucketCollection ? ArchiveFormat.bucketPrefix + item.name : item.name), "ordered": false]
        if item.kind == .timeSeries, !hasBucketCollection { command["rawData"] = true }
        if keepsEmptyTimestamps { command["bypassEmptyTsReplacement"] = true }
        if outcomes[position].bypassesValidation { command["bypassDocumentValidation"] = true }

        let reply: MongoDocument
        do {
            reply = try await operation.send(documents, as: "documents", in: command, database: database, .counted)
        } catch let failure as ServerFailure where keepsEmptyTimestamps && failure.isAny(of: ServerFailure.Code.unknownOption) {
            // Nothing was inserted: a compatible server that looks like a newer one.
            keepsEmptyTimestamps = false
            return try await insert(documents, into: item, at: position)
        } catch let failure as ServerFailure
            where outcomes[position].bypassesValidation && failure.isAny(of: ServerFailure.Code.unauthorized.union(ServerFailure.Code.unknownOption)) {
            // Nothing was inserted. The role “readWrite” cannot do it, and then the documents that are refused are counted.
            outcomes[position].bypassesValidation = false
            return try await insert(documents, into: item, at: position)
        } catch let failure as ServerFailure where failure.code == ServerFailure.Code.mixedSchema && !outcomes[position].takesMixedBuckets {
            return try await insertMixed(documents, into: item, at: position)
        } catch let failure as ServerFailure where hasBucketCollection && failure.isAny(of: ServerFailure.Code.unauthorized) {
            var error = failure.error
            error.message += " The documents of a time series need the role “restore”."
            throw DBError.server(error)
        }

        inserted += Int(clamping: min(max(0, reply["n"]?.integerValue ?? 0), Int64(documents.count)))
        if let failure = WriteOutcome.interruption(in: reply) { throw WriteOutcome.unknown(because: failure, in: reply) }
        if let failure = WriteOutcome.missingConfirmation(in: reply), unconfirmed == nil { unconfirmed = DBError.server(failure.error).localizedDescription }
        var mixed: Set<Int> = []
        for error in (reply["writeErrors"]?.arrayValue ?? []).compactMap(\.documentValue) {
            switch error["code"]?.integerValue {
            case ServerFailure.Code.duplicateKey: outcomes[position].duplicates += 1
            case ServerFailure.Code.documentValidation:
                outcomes[position].invalid += 1
                if outcomes[position].firstInvalid == nil { outcomes[position].firstInvalid = ServerFailure(details: error).error.message }
            case ServerFailure.Code.mixedSchema where !outcomes[position].takesMixedBuckets: mixed.insert(Int(clamping: error["index"]?.integerValue ?? -1))
            default: throw ServerFailure(details: error)
            }
        }
        if !mixed.isEmpty { try await insertMixed(documents.selecting(mixed), into: item, at: position) }
    }

    /// Buckets of old servers can have values of several types in one field, and the collection has to allow it:
    /// https://www.mongodb.com/docs/manual/reference/command/collMod/#time-series-collections
    private mutating func insertMixed(_ documents: RawDocuments, into item: RestorePlan.Item, at position: Int) async throws {
        outcomes[position].takesMixedBuckets = true
        _ = try await operation.call(["collMod": .string(item.name), "timeseriesBucketsMayHaveMixedSchemaData": true], database: database, .first, .counted)
        try await insert(documents, into: item, at: position)
    }

    // MARK: Indexes and views

    private mutating func createIndexes() async throws {
        for (position, item) in plan.items.enumerated() {
            guard let item, item.kind != .view, let definition = try outcomes[position].keptDefinition ?? item.definition() else { continue }
            var indexes = definition.secondaryIndexes
            guard !indexes.isEmpty else { continue }
            current = "Indexes of \(item.name)"
            report(offset: input.size)
            if outcomes[position].isExtended { indexes = try await withoutExpirations(indexes, of: item) }
            guard !indexes.isEmpty else { continue }
            do {
                try await create(indexes, on: item.name)
            } catch let failure as ServerFailure where !Self.stopsEverything(failure) {
                // One wrong index stops all of them.
                for index in indexes {
                    var reason = failure
                    do {
                        if indexes.count > 1 { try await create([index], on: item.name); continue }
                    } catch let failure as ServerFailure where !Self.stopsEverything(failure) {
                        reason = failure
                    }
                    let name = index["name"]?.stringValue ?? ""
                    warnings.append("The index “\(name)” of “\(item.name)” was not created: \(DBError.server(reason.error).localizedDescription).")
                }
            }
        }
        current = nil
    }

    /// An index with a time makes the server delete the documents that the collection had before, and nobody can undo that.
    private mutating func withoutExpirations(_ indexes: [MongoDocument], of item: RestorePlan.Item) async throws -> [MongoDocument] {
        let expiring = indexes.filter { CollectionDefinition.expiration(of: $0) != nil }
        guard !expiring.isEmpty else { return indexes }
        var present: [MongoDocument] = []
        if let entry = existing[ExactName(item.name)] { present = try await CollectionCatalog(operation: operation, database: database).indexes(of: entry) ?? [] }
        for index in expiring {
            guard let expiration = CollectionDefinition.expiration(of: index),
                  !present.contains(where: { $0["key"] == index["key"] && CollectionDefinition.expiration(of: $0) == expiration }) else { continue }
            let name = index["name"]?.stringValue ?? ""
            warnings.append("The index “\(name)” of “\(item.name)” was not created: the server would delete the documents that the collection already had "
                + "(\(expiration.text)).")
        }
        return indexes.filter { CollectionDefinition.expiration(of: $0) == nil }
    }

    private func create(_ indexes: [MongoDocument], on name: String) async throws {
        let command: MongoDocument = ["createIndexes": .string(name), "indexes": .array(indexes.map(MongoValue.document))]
        _ = try await operation.call(command, database: database, .first, .counted)
    }

    /// Any other failure is about one index or one view, and the rest can go on without it.
    private static func stopsEverything(_ failure: ServerFailure) -> Bool {
        failure.isAny(of: ServerFailure.Code.halfway.union(ServerFailure.Code.notPrimary))
    }

    private mutating func createViews() async throws {
        for position in try plan.viewOrder() {
            guard let item = plan.items[position], let definition = try item.definition() else { continue }
            current = item.name
            report(offset: input.size)
            hasChanges = true
            do {
                if options.replacesExisting, existing[ExactName(item.name)] != nil { try await drop(item.name) }
                _ = try await operation.call(definition.creation(of: item.name), database: database, .first, .counted)
                createdViews += 1
            } catch let failure as ServerFailure where !Self.stopsEverything(failure) {
                let reason = failure.code == ServerFailure.Code.namespaceExists ? "it already exists" : DBError.server(failure.error).localizedDescription
                warnings.append("The view “\(item.name)” was not created: \(reason).")
            }
        }
        current = nil
    }

    // MARK: Telling what happened

    private var total: Int { plan.items.count { $0 != nil } }
    private var collections: Int { plan.items.count { $0 != nil && $0?.kind != .view } }
    private var completeCollections: Int { outcomes.count(where: \.isComplete) }

    private func report(offset: Int64) {
        progress(DumpProgress(current: current, completedObjects: completeCollections + createdViews, totalObjects: total, bytes: offset, totalBytes: input.size))
    }

    private mutating func warnAboutDocuments() {
        if !addedTo.isEmpty {
            warnings.append("\(quotedList(addedTo)) already existed: the documents were added to the ones that were there, and the options did not change.")
        }
        if !undefined.isEmpty {
            warnings.append("The archive does not have all the options and indexes of \(quotedList(undefined)): what it does not say was not created.")
        }
        if !maybeSharded.isEmpty {
            warnings.append("This user cannot check whether \(quotedList(maybeSharded)) had a shard key. If so, it was dropped with the old documents.")
        }
        for (outcome, item) in zip(outcomes, plan.items) {
            guard let item else { continue }
            if outcome.duplicates > 0 {
                warnings.append("\(counted(outcome.duplicates, "document")) of “\(item.name)” not inserted: the collection already had others with the same _id, "
                    + "or with the same value in a unique index.")
            }
            if outcome.invalid > 0 {
                warnings.append("\(counted(outcome.invalid, "document")) of “\(item.name)” not inserted: the validation rules of the collection reject them. "
                    + (outcome.firstInvalid ?? ""))
            }
        }
        if let unconfirmed { warnings.append("The replica set did not confirm all the documents, so a failover could undo some: \(unconfirmed).") }
    }

    /// The error, with what it leaves in the database.
    private func explained(_ error: any Error) -> any Error {
        let error = (error as? ServerFailure)?.dbError ?? (error as? DBError) ?? DBError.connection(error.localizedDescription)
        guard hasChanges else { return error.adding("Nothing was changed.") }
        // The last ones that were sent may be there too.
        let documents = inserted == 0 ? "no documents were confirmed" : "at least \(counted(inserted, "document")) inserted"
        var state = "Nothing is undone: \(documents), and \(completeCollections) of \(counted(collections, "collection")) complete."
        if phase == .documents, let current { state += " It stopped at “\(current)”, before the indexes and the views." }
        let lost = zip(outcomes, plan.items).compactMap { outcome, item in outcome.wasDropped && !outcome.isComplete ? item?.name : nil }
        if !lost.isEmpty { state += " What \(quotedList(lost)) had before was already dropped." }
        if phase == .indexes { state += " Some indexes and the views are missing." }
        if phase == .views { state += " Some views are missing." }
        return error.adding(state)
    }
}

private extension DBError {
    func adding(_ text: String) -> DBError {
        func joined(_ message: String) -> String { message + (message.hasSuffix(".") ? " " : ". ") + text }
        switch self {
        case .connection(let message): return .connection(joined(message))
        case .authentication(let message): return .authentication(joined(message))
        case .tls(let message): return .tls(joined(message))
        case .tunnel(let message): return .tunnel(joined(message))
        case .syntax(let message, let position): return .syntax(message: joined(message), position: position)
        case .timeout(let message): return .timeout(joined(message))
        case .outcomeUnknown(let message): return .outcomeUnknown(joined(message))
        case .unsupported(let message): return .unsupported(joined(message))
        case .conflict(let message): return .conflict(joined(message))
        case .protocolViolation(let message): return .protocolViolation(joined(message))
        case .file(let message): return .file(joined(message))
        case .cancelled: return .cancelled
        case .server(var error):
            error.message = joined(error.message)
            return .server(error)
        }
    }
}
