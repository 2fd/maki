import DBCore
import Foundation

struct DemoDocument: Sendable {
    /// Relaxed Extended JSON, as the user wrote it.
    var text: String
    var tree: JSONValue

    var id: JSONValue? { tree.fields?["_id"] }
}

struct DemoCollection: Sendable {
    let name: String
    var comment: String?
    var indexes: [IndexInfo]
    /// Order of the known fields in the grid. Others go after them.
    let fieldOrder: [String]
    var documents: [DemoDocument]
}

struct DemoDocumentStore: Sendable {
    var collections: [DemoCollection] = []
    private var lastID: UInt64 = 0

    init(collections: [DemoCollection] = []) { self.collections = collections }

    /// `nil` when it does not exist, which in MongoDB reads as an empty collection.
    func collection(_ name: String) -> DemoCollection? { collections.first { $0.name == name } }

    var objects: [ObjectInfo] {
        collections.map { collection in
            ObjectInfo(ref: ObjectRef(name: collection.name, kind: .collection), estimatedRows: collection.documents.count,
                       sizeBytes: collection.documents.reduce(0) { $0 + $1.text.utf8.count }, comment: collection.comment)
        }.sorted { $0.ref.name < $1.ref.name }
    }

    func structure(of object: ObjectRef) throws -> ObjectStructure {
        guard let collection = collection(object.name) else {
            throw DBError.server(ServerError(message: "ns does not exist: \(object.name)", code: "NamespaceNotFound"))
        }
        return ObjectStructure(ref: ObjectRef(name: collection.name, kind: .collection), columns: Self.columns(of: collection.documents, in: collection),
                               indexes: collection.indexes)
    }

    // MARK: Reads

    func browse(_ request: BrowseRequest) throws -> ResultSet {
        guard let collection = collection(request.object.name) else { return ResultSet(documents: []) }
        let matching = try documents(of: collection, filter: request.filter, sort: request.sort)
        return Self.result(Array(matching.dropFirst(max(0, request.offset)).prefix(max(0, request.limit))), in: collection)
    }

    func count(_ object: ObjectRef, filter: RowFilter) throws -> RowCount {
        RowCount(value: try collection(object.name).map { try documents(of: $0, filter: filter).count } ?? 0, isEstimate: false)
    }

    func documents(of collection: DemoCollection, filter: RowFilter, sort: [DBCore.SortOrder] = []) throws -> [DemoDocument] {
        var documents = collection.documents
        if case .raw(let text) = filter {
            let filter = try DocumentFilter(text)
            documents = try documents.filter { try filter.matches($0.tree) }
        }
        let columns = Self.columns(of: documents, in: collection)
        let query = RowQuery(columns: columns, ignoresCase: false, sortsNullFirst: true)
        return query.positions(in: documents.map { Self.row($0, columns: columns) }, filter: filter, sort: sort).map { documents[$0] }
    }

    static func result(_ documents: [DemoDocument], in collection: DemoCollection) -> ResultSet {
        let columns = columns(of: documents, in: collection)
        return ResultSet(columns: columns.map { ResultColumn(name: $0.name, typeName: $0.typeName, kind: $0.kind) },
                         rows: documents.map { row($0, columns: columns) }, documents: documents.map(\.text))
    }

    private static func row(_ document: DemoDocument, columns: [ColumnInfo]) -> ResultRow {
        columns.map { document.tree.fields?[$0.name]?.cell.value ?? .null }
    }

    /// Top level fields, typed by the first document that has a value.
    private static func columns(of documents: [DemoDocument], in collection: DemoCollection) -> [ColumnInfo] {
        var types: [String: (typeName: String, kind: ValueKind)] = [:]
        for document in documents {
            for (name, value) in document.tree.fields ?? [:] where types[name] == nil || types[name]?.typeName == "null" {
                types[name] = (value.cell.typeName, value.cell.kind)
            }
        }
        let known = collection.fieldOrder.filter { types[$0] != nil }
        return (known + Set(types.keys).subtracting(known).sorted()).map { name in
            ColumnInfo(name: name, typeName: types[name]?.typeName ?? "", kind: types[name]?.kind ?? .other, isNullable: name != "_id", isPrimaryKey: name == "_id")
        }
    }

    // MARK: Changes

    /// Shell statements for the preview. They have the same mistakes as `apply`, except the ones that depend on the data.
    static func statements(for changes: ChangeSet) throws -> [String] {
        let collection = "db.\(changes.object.name)"
        return try changes.changes.map { change in
            switch change {
            case .insertDocument(let json): "\(collection).insertOne(\(try document(json).text))"
            case .replaceDocument(let identity, let json): "\(collection).replaceOne({_id: \(try id(identity).text)}, \(try document(json).text))"
            case .delete(let identity): "\(collection).deleteOne({_id: \(try id(identity).text)})"
            case .insert, .update: throw DBError.unsupported("Edit the whole document instead of its fields.")
            }
        }
    }

    /// Call it on a copy: after an error the store keeps the changes made so far.
    mutating func apply(_ changes: ChangeSet) throws {
        _ = try Self.statements(for: changes)
        guard let index = collections.firstIndex(where: { $0.name == changes.object.name }) else {
            throw DBError.conflict("The collection no longer exists.")
        }
        for change in changes.changes {
            switch change {
            case .insertDocument(let json):
                var document = try Self.document(json)
                if document.id == nil { document = try addingID(to: document) }
                guard !collections[index].documents.contains(where: { $0.id == document.id }) else {
                    throw DBError.server(ServerError(message: "E11000 duplicate key error collection: \(changes.object.name) index: _id_", code: "DuplicateKey"))
                }
                collections[index].documents.append(document)
            case .replaceDocument(let identity, let json):
                let position = try onlyDocument(with: identity, in: index)
                var document = try Self.document(json)
                let id = collections[index].documents[position].id ?? .null
                if document.id == nil { document = try Self.document(document, withID: id) }
                guard document.id == id else {
                    throw DBError.server(ServerError(message: "the (immutable) field '_id' was found to have been altered", code: "ImmutableField"))
                }
                collections[index].documents[position] = document
            case .delete(let identity):
                collections[index].documents.remove(at: try onlyDocument(with: identity, in: index))
            case .insert, .update:
                throw DBError.unsupported("Edit the whole document instead of its fields.")
            }
        }
    }

    /// DAT-5
    private func onlyDocument(with identity: [String: DBValue], in collection: Int) throws -> Int {
        let id = try Self.id(identity)
        guard let position = collections[collection].documents.firstIndex(where: { $0.id == id }) else {
            throw DBError.conflict("The document no longer exists. Nothing was saved. Refresh and try again.")
        }
        return position
    }

    /// Accepts the Extended JSON of the contract and also the cell of the grid, which shows an ObjectId as its 24 digits.
    private static func id(_ identity: [String: DBValue]) throws -> JSONValue {
        switch identity["_id"] {
        case .json(let text)?: return try .parse(text)
        case .int(let value)?: return .int(value)
        case .text(let text)? where text.wholeMatch(of: /[0-9a-f]{24}/) != nil: return .object(["$oid": .string(text)])
        case .text(let text)?: return .string(text)
        default: throw DBError.unsupported("The document has no _id that identifies it.")
        }
    }

    private static func document(_ json: String) throws -> DemoDocument {
        let tree = try JSONValue.parse(json)
        guard tree.fields != nil else { throw DBError.syntax(message: "The document must be a JSON object.", position: nil) }
        return DemoDocument(text: json.trimmingCharacters(in: .whitespacesAndNewlines), tree: tree)
    }

    private static func document(_ document: DemoDocument, withID id: JSONValue) throws -> DemoDocument {
        let isEmpty = document.tree.fields?.isEmpty ?? true
        return try self.document("{\"_id\": \(id.text)\(isEmpty ? "" : ", ")\(document.text.dropFirst())")
    }

    private mutating func addingID(to document: DemoDocument) throws -> DemoDocument {
        lastID += 1
        let digits = String(lastID, radix: 16)
        return try Self.document(document, withID: .object(["$oid": .string("6943f000" + String(repeating: "0", count: 16 - digits.count) + digits)]))
    }
}
