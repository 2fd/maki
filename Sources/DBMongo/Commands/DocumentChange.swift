import DBCore
import DBLanguage

/// One staged change as the write that carries it out. The preview and the command come from the same values, so what is
/// shown is what runs (DAT-4).
struct DocumentChange: Sendable, Hashable {
    private enum Write: Hashable {
        case insert(MongoDocument)
        case replace(id: MongoValue, MongoDocument)
        case set(id: MongoValue, MongoDocument)
        case delete(id: MongoValue)
    }

    private let write: Write
    private let collection: String

    init(_ change: RowChange, in set: ChangeSet) throws(DBError) {
        collection = set.object.name
        let types = Dictionary(set.columns.map { ($0.name, $0.typeName) }) { first, _ in first }
        switch change {
        case .insertDocument(let json): write = .insert(try Self.document(json))
        case .insert(let values):
            let order = Dictionary(set.columns.enumerated().map { ($1.name, $0) }) { first, _ in first }
            let names = values.keys.sorted { (order[$0] ?? .max, $0) < (order[$1] ?? .max, $1) }
            var document = MongoDocument()
            for name in names {
                guard let value = values[name] else { continue }
                document.append(name, try LiteralText.value(value, type: types[name], field: name))
            }
            write = .insert(try Self.checked(document))
        case .replaceDocument(let identity, let json):
            let id = try Self.identity(identity, type: types["_id"])
            let document = try Self.document(json)
            // The server would refuse it too, with an obscure message.
            guard document["_id"].map({ $0 == id }) ?? true else {
                throw .unsupported("The _id of a document cannot change. Duplicate the document and delete this one.")
            }
            write = .replace(id: id, document)
        case .update(let identity, let values):
            let id = try Self.identity(identity, type: types["_id"])
            var fields = MongoDocument()
            for (name, value) in values.sorted(by: { $0.key < $1.key }) {
                guard name != "_id" else { throw .unsupported("The _id of a document cannot change.") }
                // `$set` reads dots as paths.
                guard !name.isEmpty, !name.contains("."), name.utf8.first != 0x24 else {
                    throw .unsupported("The field “\(name)” can only be edited in the document.")
                }
                fields.append(name, try LiteralText.value(value, type: types[name], field: name))
            }
            guard !fields.isEmpty else { throw .unsupported("This change has no values.") }
            write = .set(id: id, fields)
        case .delete(let identity): write = .delete(id: try Self.identity(identity, type: types["_id"]))
        }
    }

    // MARK: Forms

    /// Without the session fields of a transaction.
    var command: MongoDocument {
        let name = MongoValue.string(collection)
        switch write {
        case .insert(let document): return ["insert": name, "documents": [.document(document)]]
        case .replace(let id, let document): return ["update": name, "updates": [["q": ["_id": id], "u": .document(document), "multi": false]]]
        case .set(let id, let fields): return ["update": name, "updates": [["q": ["_id": id], "u": ["$set": .document(fields)], "multi": false]]]
        case .delete(let id): return ["delete": name, "deletes": [["q": ["_id": id], "limit": 1]]]
        }
    }

    /// `db.users.replaceOne({_id: 1}, {name: "Ana"})`
    var text: String {
        let (method, arguments): (String, [MongoValue]) = switch write {
        case .insert(let document): ("insertOne", [.document(document)])
        case .replace(let id, let document): ("replaceOne", [["_id": id], .document(document)])
        case .set(let id, let fields): ("updateOne", [["_id": id], ["$set": .document(fields)]])
        case .delete(let id): ("deleteOne", [["_id": id]])
        }
        return "\(MongoshText.collection(collection)).\(method)(\(arguments.map(MongoshText.value).joined(separator: ", ")))"
    }

    // MARK: Reading

    private static func document(_ json: String) throws(DBError) -> MongoDocument {
        do {
            return try checked(MongoDocument(extendedJSON: json))
        } catch let error as DBError {
            throw error
        } catch {
            throw .syntax(message: "This is not a valid document.", position: nil)
        }
    }

    /// With a first field such as `$set`, the server would run an update instead of storing the document.
    private static func checked(_ document: MongoDocument) throws(DBError) -> MongoDocument {
        if let field = document.first(where: { $0.key.utf8.first == 0x24 }) {
            throw .unsupported("The fields of a document cannot start with “$”: \(field.key).")
        }
        return document
    }

    /// The `_id` comes as Extended JSON. A bare text is also accepted, with the type of the column.
    private static func identity(_ identity: [String: DBValue], type: String?) throws(DBError) -> MongoValue {
        guard identity.count == 1, let value = identity["_id"] else { throw .unsupported("Documents are identified by their _id.") }
        if case .text(let text) = value, let id = try? MongoValue(extendedJSON: text) { return id }
        return try LiteralText.value(value, type: type, field: "_id")
    }
}
