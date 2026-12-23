import DBCore
import DBLanguage

/// Decides what a copy has and what it lacks, before its first byte. The archive begins with the list of its collections, and has no way to
/// take one back or to say that something is missing in it: a restore would take a collection that nobody could read for an empty one.
struct CopySurvey {
    struct Item: Sendable {
        let collection: ArchivedCollection
        /// The name of the collection in its blocks.
        let block: String
        /// How to read its documents. `nil` when the copy does not have them.
        let find: MongoDocument?
        var name: String { collection.name }
    }

    private let request: DumpRequest
    private let database: String
    private let version: ServerVersion
    private let isRouter: Bool
    private let runner: CommandRunner
    private let catalog: CollectionCatalog

    /// In the order of the archive.
    private(set) var items: [Item] = []
    private(set) var omissions = Omissions()
    /// What only matters to who makes the copy, or what the archive shows by itself.
    private var notes: [String] = []
    private var withoutOptions: [String] = []
    private var withoutIndexes: [String] = []
    private var encrypted: [String] = []
    private var mayHaveSearchIndexes: Bool

    init(_ request: DumpRequest, database: String, version: ServerVersion, isRouter: Bool, operation: MongoLink.Operation) {
        self.request = request
        self.database = database
        self.version = version
        self.isRouter = isRouter
        runner = CommandRunner(operation: operation, database: database)
        catalog = CollectionCatalog(operation: operation, database: database)
        mayHaveSearchIndexes = version.mayHaveSearchIndexes
    }

    mutating func run() async throws {
        for entry in try await chosenEntries() {
            if let item = try await item(for: entry) { items.append(item) }
        }
    }

    var warnings: [String] {
        var warnings = omissions.warnings
        if !withoutOptions.isEmpty { warnings.append("The copy does not have the options of \(quotedList(withoutOptions)): this user cannot read them.") }
        if !withoutIndexes.isEmpty { warnings.append("The copy does not have the indexes of \(quotedList(withoutIndexes)): this user cannot read them.") }
        if !encrypted.isEmpty {
            warnings.append("The copy of \(quotedList(encrypted)) cannot be restored, neither by this app nor by “mongorestore”, because of its Queryable Encryption.")
        }
        return warnings + notes
    }

    // MARK: Collections

    private mutating func chosenEntries() async throws -> [CollectionCatalog.Entry] {
        let (all, isComplete) = try await catalog.entries()
        guard let objects = request.objects else {
            if !isComplete { omissions.add(.hidden) }
            // `mongodump` leaves out the same ones. The others are made by the server from what is in the copy.
            let entries = all.filter { !$0.name.hasPrefix("system.") || $0.name == RestorePlan.storedFunctions }
            if entries.isEmpty { notes.append("The database “\(database)” has no collections.") }
            if all.contains(where: { ["system.users", "system.roles"].contains($0.name) }) {
                omissions.add(.users)
            } else if request.content != .dataOnly {
                switch try await catalog.hasUsers() {
                case true?: omissions.add(.users)
                case false?: break
                case nil: omissions.add(.unknownUsers)
                }
            }
            return entries
        }
        guard !objects.isEmpty else { throw DBError.unsupported("There is nothing to copy: no collection was chosen.") }
        let wanted = Set(objects.map { ExactName($0.name) })
        let entries = all.filter { wanted.contains(ExactName($0.name)) }
        let missing = wanted.subtracting(entries.map { ExactName($0.name) }).map(\.text).sorted()
        guard missing.isEmpty else {
            let doubt = isComplete ? "" : ", or this user cannot see it"
            throw DBError.server(ServerError(message: "The database “\(database)” does not have \(quotedList(missing))\(doubt).", code: "NamespaceNotFound"))
        }
        return entries
    }

    /// `nil` when the archive must not have it in its list.
    private mutating func item(for entry: CollectionCatalog.Entry) async throws -> Item? {
        // Views are only a definition. Time series without theirs would be useless.
        if entry.kind == .view, request.content == .dataOnly {
            if request.objects != nil { notes.append("The view “\(entry.name)” is not in the copy, because it has no data of its own.") }
            return nil
        }
        guard entry.kind == .collection || entry.options != nil else {
            omissions.add(.undefined, entry.name)
            return nil
        }
        let (block, find) = source(of: entry), hasData = entry.kind != .view && request.content != .structureOnly
        if hasData, try await !canRead(find) {
            omissions.add(entry.kind == .timeSeries ? .unreadableSeries : .unreadable, entry.name)
            return nil
        }
        var collection = ArchivedCollection(database: database, name: entry.name, type: entry.type, metadata: try await metadata(of: entry))
        do {
            _ = try CollectionDefinition(of: collection)
        } catch {
            omissions.add(.oversized, entry.name)
            guard entry.kind == .collection else { return nil }
            collection.metadata = ""
        }
        return Item(collection: collection, block: block, find: hasData ? find : nil)
    }

    /// A time series is copied as the server stores it, in buckets, as `mongodump` does: it is smaller, and nothing is computed again.
    private func source(of entry: CollectionCatalog.Entry) -> (block: String, find: MongoDocument) {
        guard entry.kind == .timeSeries else { return (entry.name, ["find": .string(entry.name)]) }
        guard !version.hasRawData else { return (entry.name, ["find": .string(entry.name), "rawData": true]) }
        let name = ArchiveFormat.bucketPrefix + entry.name
        return (name, ["find": .string(name)])
    }

    /// The roles of an application do not cover the buckets of a time series, and a role can lack any collection. When one was asked for by
    /// its name, that is an error.
    private func canRead(_ find: MongoDocument) async throws -> Bool {
        var find = find
        find["limit"] = 1
        find["singleBatch"] = true
        do {
            try await runner.forEachBatch(find) { _, _ in }
            return true
        } catch let failure as ServerFailure where failure.isAny(of: ServerFailure.Code.unauthorized) && request.objects == nil {
            return false
        }
    }

    // MARK: Definitions

    /// Empty when the copy does not have it.
    private mutating func metadata(of entry: CollectionCatalog.Entry) async throws -> String {
        var definition = CollectionDefinition(options: entry.options, indexes: nil)
        if definition.isEncrypted { encrypted.append(entry.name) }
        // Without it, nobody would know that these documents need more than a collection.
        guard request.content != .dataOnly || definition.isEncrypted || entry.kind == .timeSeries else { return "" }
        definition.indexes = try await catalog.indexes(of: entry)
        if definition.options == nil { withoutOptions.append(entry.name) }
        if definition.indexes == nil { withoutIndexes.append(entry.name) }
        if request.content != .dataOnly {
            try await lookForSearchIndexes(of: entry)
            try await lookForShardKey(of: entry)
        }
        return definition.metadata(name: entry.name, type: entry.type, identifier: entry.identifier)
    }

    private mutating func lookForSearchIndexes(of entry: CollectionCatalog.Entry) async throws {
        guard mayHaveSearchIndexes, entry.kind == .collection || entry.kind == .view && version.listsSearchIndexesOfViews else { return }
        switch try await catalog.searchIndexes(of: entry.name) {
        case .none: break
        case .some: omissions.add(.searchIndexes, entry.name)
        case .unknown: omissions.add(.unknownSearchIndexes, entry.name)
        case .unsupported: mayHaveSearchIndexes = false
        }
    }

    private mutating func lookForShardKey(of entry: CollectionCatalog.Entry) async throws {
        guard isRouter, entry.kind != .view else { return }
        switch try await catalog.isSharded(entry.name) {
        case true?: omissions.add(.shardKeys, entry.name)
        case false?: break
        case nil: omissions.add(.unknownShardKeys, entry.name)
        }
    }
}
