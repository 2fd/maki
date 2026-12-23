/// A database command, ready to send. Classification and execution use `body`, never the text again (RO-7).
public struct MongoCommand: Sendable, Hashable {
    /// Tells how to read the response. It never decides permissions: check `body` for that.
    public enum Kind: Sendable, Hashable {
        /// The response has a cursor.
        case find, aggregate, listCollections, listIndexes
        /// An aggregation whose only document has the count in `n`. No document means zero.
        case countDocuments
        /// The response has the count in `n`.
        case count
        /// The response has an array in `values`.
        case distinct
        case insert, update, delete, findAndModify
        /// The response has an array in `databases`.
        case listDatabases
        case explain
        /// Any other command: the response is one document.
        case other
    }

    public let kind: Kind
    /// `nil` for commands on the database.
    public let collection: String?
    /// The command as the server expects it: its name is the first field. Options such as sort and limit are inside.
    /// Without `$db`, which the driver adds.
    public let body: MongoDocument

    /// First key of `body`, e.g. `find`.
    public var name: String { body.first?.key ?? "" }
    /// The server runs this command only on the `admin` database.
    public var requiresAdminDatabase: Bool { kind == .listDatabases }

    init(kind: Kind, collection: String?, body: MongoDocument) {
        self.kind = kind
        self.collection = collection
        self.body = body
    }

    /// A command written by the user as a document.
    init(raw body: MongoDocument) {
        let first = body.first
        self.kind = switch first?.key {
        case "find": .find
        case "aggregate": .aggregate
        case "count": .count
        case "distinct": .distinct
        case "insert": .insert
        case "update": .update
        case "delete": .delete
        case "findAndModify", "findandmodify": .findAndModify
        case "listCollections": .listCollections
        case "listIndexes": .listIndexes
        case "listDatabases": .listDatabases
        case "explain": .explain
        default: .other
        }
        self.collection = kind == .explain ? first?.value.documentValue?.first?.value.stringValue : first?.value.stringValue
        self.body = body
    }
}
