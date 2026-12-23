import DBCore
import DBLanguage

/// What creates a collection, a view or a time series again: the metadata of an archive.
struct CollectionDefinition: Sendable, Hashable {
    /// Far above any real definition, and small enough to read it all.
    private static let maximumLength = 4 << 20
    /// A field that only this app writes, with the names of the parts that who made the archive could not read. Without it, a restore would
    /// take them for empty, and leave the collection without its rules and its unique indexes. `mongorestore` ignores it.
    private static let unknown = "unknown"

    /// As `listCollections` has them. `nil` when nobody could read them.
    var options: MongoDocument?
    /// As `listIndexes` has them. `nil` when nobody could read them.
    var indexes: [MongoDocument]?

    init(options: MongoDocument?, indexes: [MongoDocument]?) {
        self.options = options
        self.indexes = indexes
    }

    /// `nil` when the archive has no definition.
    init?(of collection: ArchivedCollection) throws(DBError) {
        guard !collection.metadata.isEmpty else { return nil }
        let invalid = ArchiveFormat.damaged("the definition of “\(collection.name)” cannot be read")
        guard collection.metadata.utf8.count <= Self.maximumLength, let document = try? MongoDocument(archivedJSON: collection.metadata) else { throw invalid }
        let options = document["options"] ?? [:], indexes = document["indexes"] ?? []
        guard let options = options.documentValue ?? (options == .null ? [:] : nil), let list = indexes.arrayValue ?? (indexes == .null ? [] : nil) else {
            throw invalid
        }
        let documents = list.compactMap(\.documentValue), unknown = document[Self.unknown]?.arrayValue ?? []
        self.init(options: unknown.contains("options") ? nil : options, indexes: unknown.contains("indexes") ? nil : documents)
        guard documents.count == list.count, collection.type != ArchivedCollection.timeSeries || kind == .timeSeries else { throw invalid }
    }

    var isComplete: Bool { options != nil && indexes != nil }
    /// Queryable Encryption. Servers refuse the documents of a copy: https://www.mongodb.com/docs/database-tools/mongorestore/
    var isEncrypted: Bool { options?["encryptedFields"] != nil }

    var kind: CollectionShape.Kind {
        if options?["viewOn"] != nil { .view } else if options?["timeseries"] != nil { .timeSeries } else { .collection }
    }

    /// The same, with the parts that it lacks as another one has them.
    func completed(by other: CollectionDefinition) -> CollectionDefinition {
        CollectionDefinition(options: options ?? other.options, indexes: indexes ?? other.indexes)
    }

    /// The fields and the style are the ones that `mongorestore` requires. Empty when nothing is known.
    func metadata(name: String, type: String, identifier: String?) -> String {
        guard options != nil || indexes != nil else { return "" }
        var document: MongoDocument = [:]
        if let options, !options.isEmpty { document["options"] = .document(options) }
        document["indexes"] = .array((indexes ?? []).map(MongoValue.document))
        if let identifier { document["uuid"] = .string(identifier) }
        document["collectionName"] = .string(name)
        document["type"] = .string(type)
        if options == nil { document[Self.unknown] = ["options"] }
        if indexes == nil { document[Self.unknown] = ["indexes"] }
        return document.extendedJSON(.canonical)
    }

    // MARK: Creating it

    /// Arguments that any command takes. As options of a collection they would change how `create` runs:
    /// https://github.com/mongodb/mongo/blob/v8.0/src/mongo/idl/generic_argument.idl
    private static let commandArguments: Set<String> = [
        "create", "lsid", "txnNumber", "autocommit", "startTransaction", "coordinator", "stmtId", "readConcern", "writeConcern", "maxTimeMS", "comment",
        "apiVersion", "apiStrict", "apiDeprecationErrors", "databaseVersion", "shardVersion", "clientOperationKey", "rawData",
    ]
    /// Options that new servers refuse, and that say nothing about the data.
    private static let obsoleteOptions: Set<String> = ["autoIndexId", "recordIdsReplicated", "uuid"]

    func creation(of name: String) -> MongoDocument {
        MongoDocument([.init(key: "create", value: .string(name))] + (options ?? [:]).filter {
            !$0.key.hasPrefix("$") && !Self.commandArguments.contains($0.key) && !Self.obsoleteOptions.contains($0.key)
        })
    }

    /// The indexes that `create` does not make, ready for `createIndexes`.
    var secondaryIndexes: [MongoDocument] {
        // Without a collation of its own, a new index takes the one of the collection. In a list of indexes, having none means the simple one.
        let collation = options?["collation"]?.documentValue?["locale"]?.stringValue, needsCollation = collation != nil && collation != "simple"
        return (indexes ?? []).compactMap { index in
            guard index["clustered"] != .bool(true), !Self.isIdentity(index) else { return nil }
            // `v` is left to the server: it makes old indexes with the current version.
            var index = MongoDocument(index.filter { !["v", "ns", "background"].contains($0.key) })
            if needsCollation, index["collation"] == nil { index["collation"] = ["locale": "simple"] }
            return index
        }
    }

    private static func isIdentity(_ index: MongoDocument) -> Bool {
        guard let key = index["key"]?.documentValue, key.count == 1, key.first?.key == "_id" else { return false }
        return key.first?.value.integerValue == 1 && index["partialFilterExpression"] == nil
    }

    // MARK: Documents that expire

    /// What makes the server delete documents by itself, some time after the date that they have in a field:
    /// https://www.mongodb.com/docs/manual/core/index-ttl/
    struct Expiration: Sendable, Hashable {
        let field: String
        let seconds: Int64?

        fileprivate init(_ field: String?, _ seconds: MongoValue?) {
            self.field = String((field ?? "a date").prefix(100))
            self.seconds = seconds?.integerValue
        }

        /// `createdAt, after 3600 seconds`
        var text: String { "\(field), after \(seconds.map { counted(Int(clamping: $0), "second") } ?? "some time")" }
    }

    static func expiration(of index: MongoDocument) -> Expiration? {
        // Whatever its value is: the server decides what it takes.
        index.first { $0.key == "expireAfterSeconds" }.map { Expiration(index["key"]?.documentValue?.first?.key, $0.value) }
    }

    /// Of the indexes, and of a collection that has its own.
    var expirations: [Expiration] {
        let own = options?.first { $0.key == "expireAfterSeconds" }.map { Expiration(options?["timeseries"]?.documentValue?["timeField"]?.stringValue ?? "_id", $0.value) }
        return [own].compactMap(\.self) + (indexes ?? []).compactMap(Self.expiration)
    }

    // MARK: Contents

    /// Calls `visit` with every field name and every text in the options.
    func forEachText(_ visit: (_ text: String, _ isName: Bool) -> Void) {
        var pending = [MongoValue.document(options ?? [:])]
        while let value = pending.popLast() {
            switch value {
            case .document(let document), .javascriptWithScope(_, let document):
                for field in document {
                    visit(field.key, true)
                    pending.append(field.value)
                }
            case .array(let elements): pending += elements
            case .string(let text): visit(text, false)
            default: break
            }
        }
    }
}
