import DBCore
import DBLanguage

extension MongoSession {
    /// Counting is one round trip for each collection; past this time the rest have no estimate.
    private static let estimateBudget = Duration.milliseconds(1500)
    /// The newest documents only complete what the first ones say.
    private static let newestBudget = Duration.seconds(2)
    private static let sampleSize: Int32 = 100

    // MARK: Objects

    public func listObjects(schema: String?) async throws -> [ObjectInfo] {
        let database = database
        let list = try await link.run(timeout: Self.metadataTimeout) { operation in
            // These options work without any privilege on the database itself, only on its collections. Data Federation does not document them.
            try await Self.documents(of: operation.product == .dataFederation ? ["listCollections": 1]
                : ["listCollections": 1, "nameOnly": true, "authorizedCollections": true], operation, database)
        }
        let entries = list.compactMap { entry in entry["name"]?.stringValue.map { (name: $0, kind: CollectionShape.kind(of: entry)) } }
            .filter { !$0.name.hasPrefix("system.") }.sorted { $0.name < $1.name }
        // The server knows how many documents a collection has. For a view or a time series it would read them all.
        let counts = product.chargesForReading ? [:] : try await estimates(of: entries.filter { $0.kind == .collection }.map(\.name), in: database)
        return entries.map { ObjectInfo(ref: ObjectRef(name: $0.name, kind: $0.kind == .view ? .view : .collection), estimatedRows: counts[$0.name]) }
    }

    /// The names that are missing took too long. That never spoils the list.
    private func estimates(of names: [String], in database: String) async throws -> [String: Int] {
        guard !names.isEmpty else { return [:] }
        return try await link.run(timeout: Self.estimateBudget) { operation in
            var counts: [String: Int] = [:]
            for name in names {
                guard let deadline = operation.deadline, ContinuousClock.now < deadline else { break }
                var command: MongoDocument = ["count": .string(name)]
                command["maxTimeMS"] = operation.maxTimeMS
                do {
                    counts[name] = try await operation.call(command, database: database, .first, .harmless)["n"]?.integerValue.map(Int.init(clamping:))
                } catch is ServerFailure {
                    // Out of time, not allowed for this user, or dropped meanwhile.
                } catch DBError.timeout {
                    // The server ignored the limit.
                    break
                }
            }
            return counts
        }
    }

    // MARK: Structure

    /// Collections have no schema: the columns come from the first and the last documents. Nobody asks for them where reading has a price,
    /// because the app also describes collections by itself, to complete what the user types.
    public func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        let database = database, name = object.name
        var (shape, fields) = try await link.run(timeout: Self.metadataTimeout) { operation in
            let shape = try await Self.shape(of: name, operation, database)
            var fields = FieldSample(hasIdentity: shape.hasIdentity)
            guard !operation.product.chargesForReading else { return (shape, fields) }
            try await CommandRunner(operation: operation, database: database).forEachDocument(Self.sample(of: name)) { fields.add($0) }
            return (shape, fields)
        }
        if shape.hasIdentity, fields.documentCount == Self.sampleSize {
            fields = try await link.run(timeout: Self.newestBudget) { [fields] operation in
                var fields = fields
                var newest = Self.sample(of: name)
                newest["sort"] = ["_id": -1]
                newest["maxTimeMS"] = operation.maxTimeMS
                do {
                    try await CommandRunner(operation: operation, database: database).forEachDocument(newest) { fields.add($0) }
                } catch is ServerFailure {
                    // The first documents are enough.
                } catch DBError.timeout {
                    // The server ignored the limit.
                }
                return fields
            }
        }
        return ObjectStructure(ref: ObjectRef(name: name, kind: shape.kind == .view ? .view : .collection), columns: fields.columns,
                               indexes: shape.knownIndexes.compactMap(IndexInfo.init), ddl: shape.definition,
                               privileges: shape.kind == .view ? nil : try await privileges(on: name, in: database))
    }

    private static func sample(of name: String) -> MongoDocument {
        ["find": .string(name), "limit": .int32(sampleSize), "batchSize": .int32(sampleSize + 1)]
    }

    /// A user with privileges on the collection only can know that it exists, but not its options, and maybe not its indexes:
    /// https://www.mongodb.com/docs/manual/reference/command/listCollections/#required-access
    private static func shape(of name: String, _ operation: MongoLink.Operation, _ database: String) async throws -> CollectionShape {
        var command: MongoDocument = ["listCollections": 1, "filter": ["name": .string(name)]]
        var refusal: ServerFailure?
        var entries: [MongoDocument]
        do {
            entries = try await documents(of: command, operation, database)
        } catch let failure as ServerFailure where failure.isAny(of: ServerFailure.Code.unauthorized) {
            refusal = failure
            command["nameOnly"] = true
            command["authorizedCollections"] = true
            entries = try await documents(of: command, operation, database)
        }
        guard let entry = entries.first else {
            throw refusal ?? DBError.server(ServerError(message: "The collection “\(name)” does not exist.", code: "NamespaceNotFound"))
        }

        let kind = CollectionShape.kind(of: entry)
        var indexes = CollectionShape.Indexes.known([])
        if operation.product == .dataFederation {
            indexes = .unavailable
        } else if kind != .view {
            do {
                indexes = .known(try await documents(of: ["listIndexes": .string(name)], operation, database))
            } catch let failure as ServerFailure where failure.isAny(of: ServerFailure.Code.unauthorized) {
                indexes = .refused
            }
        }
        return CollectionShape(name: name, kind: kind, options: refusal == nil ? entry["options"]?.documentValue ?? [:] : nil, indexes: indexes,
                               product: operation.product)
    }

    /// All the documents of a command that returns a cursor.
    private static func documents(of command: MongoDocument, _ operation: MongoLink.Operation, _ database: String) async throws -> [MongoDocument] {
        var documents: [MongoDocument] = []
        try await CommandRunner(operation: operation, database: database).forEachDocument(command) { documents.append($0) }
        return documents
    }
}

/// The fields of some documents. It keeps the types only: documents can be large.
private struct FieldSample {
    private(set) var documentCount = 0
    private let hasIdentity: Bool
    private var fields: [TypeSummary] = []
    private var indexes: [String: Int] = [:]

    init(hasIdentity: Bool) {
        self.hasIdentity = hasIdentity
        if hasIdentity { add("_id", .null) }
    }

    mutating func add(_ document: MongoDocument) {
        documentCount += 1
        for field in document { add(field.key, field.value) }
    }

    private mutating func add(_ name: String, _ value: MongoValue) {
        if let index = indexes[name] {
            fields[index].add(value)
        } else if fields.count < DocumentGrid.maximumColumns {
            indexes[name] = fields.count
            fields.append(TypeSummary(name: name, first: value))
        }
    }

    var columns: [ColumnInfo] {
        fields.map { field in
            let isIdentity = hasIdentity && field.name == "_id"
            // What the server generates, while the collection is empty.
            let isUnknown = isIdentity && documentCount == 0
            return ColumnInfo(name: field.name, typeName: isUnknown ? "objectId" : field.typeName, kind: field.kind, isNullable: !isIdentity,
                              isPrimaryKey: isIdentity, isGenerated: isIdentity)
        }
    }
}
