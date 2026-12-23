import DBCore
import DBLanguage
import Foundation
import Synchronization
@testable import DBMongo

/// A server with one or more databases that knows the commands of a dump and a restore:
/// https://www.mongodb.com/docs/manual/reference/command/ over https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/
final class FakeMongo: Sendable {
    struct Collection: Sendable, Equatable {
        var documents: [MongoDocument] = []
        var options: MongoDocument = [:]
        var indexes: [MongoDocument] = [["v": 2, "key": ["_id": 1], "name": "_id_"]]
        var isView: Bool { options["viewOn"] != nil }
    }

    struct State: Sendable {
        var databases: [String: [String: Collection]] = [:]
        /// What `dbStats` says, when it says something.
        var dataSize: MongoValue?
        var commands: [String] = []
    }

    private struct Refusal: Error { let code: Int32, name: String, message: String }
    private final class Shared: Sendable { let state = Mutex(State()) }
    private let shared: Shared
    let listener: Loopback

    init(_ databases: [String: [String: Collection]] = [:], dataSize: MongoValue? = nil) async throws {
        let shared = Shared()
        shared.state.withLock { ($0.databases, $0.dataSize) = (databases, dataSize) }
        self.shared = shared
        listener = try await Loopback { peer in
            while true {
                let header = try await peer.read(16), length = Int(Self.int32(header))
                let message = [UInt8](try await peer.read(length - 16))
                let command = try Self.command(message)
                let reply: MongoDocument = shared.state.withLock { state in
                    do { return MongoDocument(try Self.answer(command, &state).fields + [.init(key: "ok", value: .double(1))]) } catch let refusal as Refusal {
                        return ["ok": .double(0), "code": .int32(refusal.code), "codeName": .string(refusal.name), "errmsg": .string(refusal.message)]
                    } catch { return ["ok": .double(0)] }
                }
                let document = try BSONEncoder.encode(reply)
                let numbers = [Int32(21 + document.count), 1].flatMap(\.littleEndianBytes) + header[4..<8] + [Int32(2013), 0].flatMap(\.littleEndianBytes)
                peer.send(numbers + [0] + document)
            }
        }
    }

    var databases: [String: [String: Collection]] { shared.state.withLock { $0.databases } }
    var commands: [String] { shared.state.withLock { $0.commands } }

    private static func int32(_ bytes: some Sequence<UInt8>) -> Int32 { Int32(bigEndianBytes: bytes.prefix(4).map { $0 }.reversed()) }

    /// Flags, a body, and maybe sequences of documents that belong to a field of it.
    private static func command(_ message: [UInt8]) throws -> MongoDocument {
        var command: MongoDocument = [:], position = 4
        while position < message.count {
            let kind = message[position], end = position + 1 + Int(int32(message[(position + 1)...]))
            if kind == 0 {
                command = MongoDocument(try BSONDecoder.document(message[(position + 1)..<end]).fields + command.fields)
            } else {
                let name = message[(position + 5)..<end].prefix { $0 != 0 }
                var documents: [MongoValue] = [], start = position + 5 + name.count + 1
                while start < end {
                    let next = start + Int(int32(message[start...]))
                    documents.append(.document(try BSONDecoder.document(message[start..<next])))
                    start = next
                }
                command[String(decoding: name, as: UTF8.self)] = .array(documents)
            }
            position = end
        }
        return command
    }

    private static func cursor(_ documents: [MongoDocument], _ namespace: String) -> MongoDocument {
        ["cursor": ["id": .int64(0), "ns": .string(namespace), "firstBatch": .array(documents.map(MongoValue.document))]]
    }

    private static func answer(_ command: MongoDocument, _ state: inout State) throws -> MongoDocument {
        guard let first = command.first, let database = command["$db"]?.stringValue else { return [:] }
        let name = first.value.stringValue ?? "", namespace = "\(database).\(name)"
        state.commands.append(first.key)
        let collection = state.databases[database]?[name]
        switch first.key {
        case "isMaster": return ["ismaster": true, "maxWireVersion": 25, "minWireVersion": 0]
        case "buildInfo": return ["version": "8.0.4"]
        case "ping": return [:]
        case "dbStats": return state.dataSize.map { ["db": .string(database), "dataSize": $0] } ?? [:]
        case "listCollections":
            return cursor((state.databases[database] ?? [:]).sorted { $0.key < $1.key }.map { name, collection in
                ["name": .string(name), "type": collection.isView ? "view" : "collection", "options": .document(collection.options)]
            }, namespace)
        case "listIndexes":
            guard let collection else { throw Refusal(code: 26, name: "NamespaceNotFound", message: "ns does not exist") }
            return cursor(collection.indexes, namespace)
        case "find": return cursor(collection?.documents ?? [], namespace)
        case "create":
            guard collection == nil else { throw Refusal(code: 48, name: "NamespaceExists", message: "already exists") }
            let options = command.filter { !["create", "$db", "lsid"].contains($0.key) }
            state.databases[database, default: [:]][name] = Collection(options: MongoDocument(options))
        case "drop":
            guard collection != nil else { throw Refusal(code: 26, name: "NamespaceNotFound", message: "ns not found") }
            state.databases[database]?[name] = nil
        case "createIndexes":
            state.databases[database, default: [:]][name, default: Collection()].indexes += (command["indexes"]?.arrayValue ?? []).compactMap(\.documentValue)
        case "insert":
            let documents = (command["documents"]?.arrayValue ?? []).compactMap(\.documentValue), known = Set((collection?.documents ?? []).compactMap { $0["_id"] })
            var errors: [MongoValue] = []
            for (index, document) in documents.enumerated() {
                if let identifier = document["_id"], known.contains(identifier) {
                    errors.append(["index": .int32(Int32(index)), "code": 11000, "errmsg": "E11000 duplicate key"])
                } else {
                    state.databases[database, default: [:]][name, default: Collection()].documents.append(document)
                }
            }
            return MongoDocument([.init(key: "n", value: .int32(Int32(documents.count - errors.count)))] + (errors.isEmpty ? [] : [.init(key: "writeErrors", value: .array(errors))]))
        default: throw Refusal(code: 59, name: "CommandNotFound", message: "no such command: '\(first.key)'")
        }
        return [:]
    }
}
