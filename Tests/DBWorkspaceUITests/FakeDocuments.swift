import DBCore
import DBLanguage
import Foundation
@testable import DBWorkspaceUI

extension FakeTable {
    static func customers(_ count: Int = 6, name: String = "customers") -> FakeTable {
        let people = [("Ana Pérez", "Montevideo", "active"), ("Li Xiaolong", "Chengdu", "active"), ("Omar Haddad", "Beirut", "paused"), ("Sofia Rossi", "Torino", "active")]
        let documents = (0..<count).map { index in
            let (name, city, status) = people[index % people.count]
            let id = "65f1a0b2c3d4e5f6a7b8" + String(format: "%04x", index)
            let extra = index % 3 == 1 ? #","orders":[{"sku":"KB-\#(index)","quantity":2,"price":{"$numberDecimal":"49.90"}},{"sku":"MS-7","quantity":1,"price":{"$numberDecimal":"19.00"}}],"notes":"Prefers the morning.\nCall first."}"# : "}"
            return #"{"_id":{"$oid":"\#(id)"},"name":"\#(name)","status":"\#(status)","age":\#(21 + index * 3),"balance":{"$numberDecimal":"\#(index * 137).50"},"visits":{"$numberLong":"\#(index)"},"address":{"city":"\#(city)","geo":[\#(index).5,-56.2]},"createdAt":{"$date":"2026-03-\#(String(format: "%02d", index % 28 + 1))T10:24:00Z"}"# + extra
        }
        return collection(documents, name: name, indexes: [IndexInfo(name: "_id_", columns: ["_id"], isUnique: true, isPrimary: true, method: "btree"), IndexInfo(name: "status_1_createdAt_-1", columns: ["status", "createdAt"], method: "btree"),
                                                           IndexInfo(name: "email_1", columns: ["email"], isUnique: true, method: "btree", predicate: #"{"email":{"$exists":true}}"#)])
    }

    static func collection(_ documents: [String], name: String = "things", kind: ObjectKind = .collection, indexes: [IndexInfo] = []) -> FakeTable {
        var table = FakeTable(structure: ObjectStructure(ref: ObjectRef(name: name, kind: kind), columns: [], indexes: indexes, ddl: "db.createCollection(\"\(name)\")"), rows: [])
        table.setDocuments(documents)
        return table
    }

    private static func kind(_ type: String) -> ValueKind {
        switch type {
        case "string": .text
        case "int", "long": .integer
        case "double", "decimal": .decimal
        case "bool": .boolean
        case "date": .temporal
        case "object", "array": .json
        default: .other
        }
    }

    /// Columns and rows from the documents, as the driver makes them.
    mutating func setDocuments(_ new: [String]) {
        documents = new
        let parsed = new.compactMap { try? MongoDocument(extendedJSON: $0) }
        var types: [(name: String, types: [String])] = [("_id", [])]
        for field in parsed.joined() {
            let index = types.firstIndex { $0.name == field.key } ?? { types.append((field.key, [])); return types.count - 1 }()
            if field.value != .null, !types[index].types.contains(field.value.typeName) { types[index].types.append(field.value.typeName) }
        }
        structure.columns = types.map { name, types in
            ColumnInfo(name: name, typeName: types.isEmpty ? "objectId" : types.joined(separator: " | "), kind: types.count == 1 ? Self.kind(types[0]) : .other, isNullable: name != "_id", isPrimaryKey: name == "_id" && structure.ref.kind == .collection, isGenerated: name == "_id")
        }
        rows = parsed.map { $0.cells(for: structure.columns) }
    }

    /// Equality of fields is enough for the tests.
    func matching(_ filter: String) throws -> [Int] {
        let filter = try MongoDocument(extendedJSON: filter)
        return (documents ?? []).indices.filter { index in
            guard let document = documents.flatMap({ try? MongoDocument(extendedJSON: $0[index]) }) else { return false }
            return filter.allSatisfy { document[$0.key] == $0.value }
        }
    }

    static func statements(for changes: ChangeSet) throws -> [String] {
        try changes.changes.map { change in
            switch change {
            case .insertDocument(let json): "db.\(changes.object.name).insertOne(\(try MongoDocument(extendedJSON: json).extendedJSON()))"
            case .replaceDocument(let identity, let json): "db.\(changes.object.name).replaceOne({_id: \(try id(identity).extendedJSON())}, \(try MongoDocument(extendedJSON: json).extendedJSON()))"
            case .delete(let identity): "db.\(changes.object.name).deleteOne({_id: \(try id(identity).extendedJSON())})"
            case .insert, .update: throw DBError.unsupported("Documents are changed whole.")
            }
        }
    }

    private static func id(_ identity: [String: DBValue]) throws -> MongoValue {
        guard identity.count == 1, case .json(let text)? = identity["_id"] else { throw DBError.unsupported("The identity is not the _id as Extended JSON.") }
        return try MongoValue(extendedJSON: text)
    }

    mutating func apply(_ changes: ChangeSet) throws {
        var documents = try (documents ?? []).map { try MongoDocument(extendedJSON: $0) }
        for change in changes.changes {
            func find(_ identity: [String: DBValue]) throws -> Int {
                let id = try Self.id(identity)
                guard let index = documents.firstIndex(where: { $0["_id"] == id }) else { throw DBError.conflict("The change did not find its document: it was changed or deleted. Nothing was saved.") }
                return index
            }
            switch change {
            case .insertDocument(let json):
                let new = try MongoDocument(extendedJSON: json)
                documents.append(new["_id"] == nil ? MongoDocument([.init(key: "_id", value: .objectID(.generate()))] + new.fields) : new)
            case .replaceDocument(let identity, let json): documents[try find(identity)] = try MongoDocument(extendedJSON: json)
            case .delete(let identity): documents.remove(at: try find(identity))
            case .insert, .update: throw DBError.unsupported("Documents are changed whole.")
            }
        }
        setDocuments(documents.map { $0.extendedJSON(.editable) })
    }
}
