import CommonCrypto
import CryptoKit
import DBCore
import DBLanguage
import Foundation
@testable import DBMongo

/// A tiny `mongod`: enough of the commands to test sessions, as https://www.mongodb.com/docs/manual/reference/command/
/// describes them. Filters only understand `{_id: value}`.
actor FakeDatabase {
    struct User: Sendable {
        var name = "ana"
        var password = "s3cret, =ñ"
        var source = "admin"
        var mechanisms = ["SCRAM-SHA-1", "SCRAM-SHA-256"]
        /// Servers before 4.4 finish with one more empty exchange.
        var needsEmptyExchange = false
    }

    enum Role: Sendable { case standalone, primary, secondary, mongos }

    var role: Role
    let user: User?
    /// By name of the collection.
    var collections: [String: [MongoDocument]]
    var views: Set<String> = []
    var timeSeries: Set<String> = []
    /// Without them, the user only has privileges on the collections.
    private(set) var hasDatabasePrivileges = true
    var indexes: [String: [MongoDocument]] = [:]
    var options: [String: MongoDocument] = [:]
    var identifiers: [String: Data] = [:]
    var version = "8.0.4"
    var snapshots = Snapshots()
    var surroundings = Surroundings()
    /// Of the services of Atlas and others.
    var service = Service()
    /// Extra fields of `hello`, such as `hosts`.
    private var hello: MongoDocument = [:]
    private var overrides: [String: FakeServer.Action] = [:]

    private var loggedIn: Set<Int> = []
    private var logins: [Int: ServerSCRAM] = [:]
    private(set) var applicationNames: [Int: String] = [:]
    private var cursors: [Int64: (collection: String, rest: ArraySlice<MongoDocument>, session: MongoValue?)] = [:]
    private var lastCursor: Int64 = 1 << 40
    private var transaction: (session: MongoValue, before: [String: [MongoDocument]])?
    private(set) var committedTransactions = 0
    private(set) var slowOperations: [Int32: (connection: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private(set) var killedOperations: [Int32] = []

    init(role: Role = .standalone, user: User? = nil, collections: [String: [MongoDocument]] = [:]) {
        self.role = role
        self.user = user
        self.collections = collections
    }

    var openCursors: Int { cursors.count }
    var slowOperationCount: Int { slowOperations.count }

    func set(role: Role) { self.role = role }
    func set(hello: MongoDocument) { self.hello = hello }
    func set(indexes: [MongoDocument], of collection: String) { self.indexes[collection] = indexes }
    func addView(_ name: String, _ documents: [MongoDocument]) {
        views.insert(name)
        collections[name] = documents
    }
    /// The server gives them no index on `_id`.
    func addTimeSeries(_ name: String, _ documents: [MongoDocument]) {
        timeSeries.insert(name)
        collections[name] = documents
    }
    func set(hasDatabasePrivileges: Bool) { self.hasDatabasePrivileges = hasDatabasePrivileges }
    /// Answers every command with this name in the same way, or only the ones on a collection.
    func override(_ command: String, on collection: String? = nil, _ action: FakeServer.Action?) {
        overrides[collection.map { "\(command) \($0)" } ?? command] = action
    }

    func configure(_ change: @Sendable (inout Service) -> Void) { change(&service) }

    nonisolated func start(identity: SecIdentity? = nil) async throws -> FakeServer { try await FakeServer(identity: identity) { await self.handle($0) } }

    // MARK: Dispatch

    func handle(_ request: FakeServer.Request) async -> FakeServer.Action {
        if let action = overrides[request.name] ?? overrides["\(request.name) \(request.command.first?.value.stringValue ?? "")"] { return action }
        do {
            return .reply(try await reply(to: request))
        } catch let failure as Failure {
            var reply: MongoDocument = ["ok": .double(0), "errmsg": .string(failure.message), "code": .int32(failure.code), "codeName": .string(failure.name)]
            if !failure.labels.isEmpty { reply["errorLabels"] = .array(failure.labels.map(MongoValue.string)) }
            return .reply(reply)
        } catch {
            return .hangUp
        }
    }

    /// Codes from https://www.mongodb.com/docs/manual/reference/error-codes/
    struct Failure: Error {
        var code: Int32
        var name: String
        var message: String
        var labels: [String] = []
    }

    private func reply(to request: FakeServer.Request) async throws -> MongoDocument {
        let command = request.command
        switch request.name {
        case "isMaster": return describe(request)
        case "hello": return try describeThroughLoadBalancer(describe(request), request)
        case "authenticate":
            guard service.logsInWithCertificate(request) else { throw Failure(code: 18, name: "AuthenticationFailed", message: "Authentication failed.") }
            loggedIn.insert(request.connection)
            return ["dbname": "$external", "user": "CN=ana", "ok": .double(1)]
        case "saslStart", "saslContinue": return try login(request)
        default: break
        }
        guard user == nil || loggedIn.contains(request.connection) else {
            throw Failure(code: 13, name: "Unauthorized", message: "Command \(request.name) requires authentication")
        }
        if role == .secondary, ["find", "aggregate", "count", "distinct", "listCollections", "listIndexes"].contains(request.name) {
            guard let mode = command["$readPreference"]?.documentValue?["mode"], mode != "primary" else {
                throw Failure(code: 13435, name: "NotPrimaryNoSecondaryOk", message: "not primary and secondaryOk=false")
            }
        }
        try admit(command)

        let collection = command.first?.value.stringValue ?? ""
        switch request.name {
        case "ping": return ["ok": .double(1)]
        case "buildInfo": return MongoDocument([.init(key: "version", value: .string(version))] + service.buildInfo.fields + [.init(key: "ok", value: .double(1))])
        case "connectionStatus": return try status(command)
        case "currentOp": return try ownOperations(request)
        case "listDatabases":
            guard request.database == "admin" else { throw Failure(code: 13, name: "Unauthorized", message: "listDatabases may only be run against the admin database.") }
            return ["databases": [["name": "shop"], ["name": "admin"]], "ok": .double(1)]
        case "listCollections":
            let wanted = command["filter"]?.documentValue?["name"]?.stringValue, isNameOnly = command["nameOnly"] == true
            guard hasDatabasePrivileges || isNameOnly && command["authorizedCollections"] == true else {
                throw Failure(code: 13, name: "Unauthorized", message: "not authorized on \(request.database) to execute command")
            }
            let entries = collections.keys.sorted().filter { wanted == nil || $0 == wanted }.map { name -> MongoDocument in
                var entry: MongoDocument = ["name": .string(name), "type": "collection", "options": [:]]
                if views.contains(name) { (entry["type"], entry["options"]) = ("view", ["viewOn": "users", "pipeline": [["$match": ["active": true]]]]) }
                if timeSeries.contains(name) { (entry["type"], entry["options"]) = ("timeseries", ["timeseries": ["timeField": "at", "metaField": "sensor"]]) }
                if let options = options[name] { entry["options"] = .document(options) }
                if let identifier = identifiers[name] { entry["info"] = ["readOnly": false, "uuid": .binary(identifier, subtype: 4)] }
                if isNameOnly { (entry["options"], entry["info"]) = (nil, nil) }
                return entry
            }
            return cursorReply(entries[...], id: 0, namespace: "\(request.database).$cmd.listCollections")
        case "listIndexes":
            guard collections[collection] != nil else { throw Failure(code: 26, name: "NamespaceNotFound", message: "ns does not exist: \(collection)") }
            guard hasDatabasePrivileges else { throw Failure(code: 13, name: "Unauthorized", message: "not authorized on \(request.database) to execute command") }
            let list: [MongoDocument] = (timeSeries.contains(collection) ? [] : [["v": 2, "key": ["_id": 1], "name": "_id_"]]) + (indexes[collection] ?? [])
            return cursorReply(list[...], id: 0, namespace: "\(request.database).\(collection)")
        case "find": return try await find(request, collection)
        case "getMore": return try getMore(command)
        case "killCursors":
            let ids = (command["cursors"]?.arrayValue ?? []).compactMap { value in if case .int64(let id) = value { id } else { nil } }
            let killed = ids.filter { cursors.removeValue(forKey: $0) != nil }
            return ["cursorsKilled": .array(killed.map(MongoValue.int64)), "cursorsNotFound": [], "cursorsAlive": [], "cursorsUnknown": [], "ok": .double(1)]
        case "count": return ["n": .int32(Int32(collections[collection]?.count ?? 0)), "ok": .double(1)]
        case "distinct":
            let key = command["key"]?.stringValue ?? ""
            var values: [MongoValue] = []
            for value in (collections[collection] ?? []).compactMap({ $0[key] }) where !values.contains(value) { values.append(value) }
            return ["values": .array(values), "ok": .double(1)]
        case "aggregate": return try aggregate(request, collection)
        case "insert": return try write(command) { try insert(command, collection) }
        case "update": return try write(command) { try update(command, collection) }
        case "delete": return try write(command) { try delete(command, collection) }
        case "commitTransaction", "abortTransaction": return try finishTransaction(request)
        case "killOp":
            guard request.database == "admin", let id = operationNumber(command["op"]) else { throw Failure(code: 13, name: "Unauthorized", message: "admin only") }
            killedOperations.append(id)
            slowOperations.removeValue(forKey: id)?.continuation.resume()
            return ["info": "attempting to kill op", "ok": .double(1)]
        case "explain":
            return ["queryPlanner": ["winningPlan": ["stage": "COLLSCAN"]], "ok": .double(1), "operationTime": .timestamp(seconds: 1, increment: 1)]
        default:
            guard let reply = try manage(command, collection) ?? tell(command, collection) else {
                throw Failure(code: 59, name: "CommandNotFound", message: "no such command: '\(request.name)'")
            }
            return reply
        }
    }

    private func describe(_ request: FakeServer.Request) -> MongoDocument {
        applicationNames[request.connection] = request.command["client"]?.documentValue?["application"]?.documentValue?["name"]?.stringValue
        var reply: MongoDocument = [
            "helloOk": true, "ismaster": .bool(role != .secondary),
            "topologyVersion": ["processId": .objectID(processID), "counter": .int64(0)],
            "maxBsonObjectSize": 16_777_216, "maxMessageSizeBytes": 48_000_000, "maxWriteBatchSize": 100_000,
            "logicalSessionTimeoutMinutes": 30, "connectionId": .int32(connectionID(request.connection)),
            "minWireVersion": 0, "maxWireVersion": 25, "readOnly": false,
        ]
        switch role {
        case .standalone: break
        case .mongos: reply["msg"] = "isdbgrid"
        case .primary, .secondary:
            reply["setName"] = "rs0"
            reply["secondary"] = .bool(role == .secondary)
            reply["hosts"] = []
        }
        for field in hello { reply[field.key] = field.value }
        if let user, let wanted = request.command["saslSupportedMechs"]?.stringValue, wanted == "\(user.source).\(user.name)" {
            reply["saslSupportedMechs"] = .array(user.mechanisms.map(MongoValue.string))
        }
        reply["ok"] = .double(1)
        return reply
    }

    private let processID = MongoObjectID.generate()
    func connectionID(_ index: Int) -> Int32 { Int32(100 + index) }

    // MARK: Login

    private func login(_ request: FakeServer.Request) throws -> MongoDocument {
        let failure = Failure(code: 18, name: "AuthenticationFailed", message: "Authentication failed.")
        guard let user, request.database == user.source, case .binary(let payload, subtype: 0) = request.command["payload"] else { throw failure }
        if request.name == "saslStart" {
            guard let mechanism = request.command["mechanism"]?.stringValue, user.mechanisms.contains(mechanism),
                  request.command["options"]?.documentValue?["skipEmptyExchange"] == true,
                  let login = ServerSCRAM(mechanism: mechanism, user: user, clientFirst: payload) else { throw failure }
            logins[request.connection] = login
            return ["conversationId": 1, "done": false, "payload": .binary(login.serverFirst, subtype: 0), "ok": .double(1)]
        }
        guard request.command["conversationId"] == 1, let login = logins[request.connection] else { throw failure }
        if payload.isEmpty, login.isProven {
            loggedIn.insert(request.connection)
            return ["conversationId": 1, "done": true, "payload": .binary(Data(), subtype: 0), "ok": .double(1)]
        }
        guard let final = login.verify(clientFinal: payload) else { throw failure }
        logins[request.connection]?.isProven = true
        if !user.needsEmptyExchange { loggedIn.insert(request.connection) }
        return ["conversationId": 1, "done": .bool(!user.needsEmptyExchange), "payload": .binary(final, subtype: 0), "ok": .double(1)]
    }

    // MARK: Reading

    /// `{id: 0}` closes the cursor. Since 5.0, a batch that ends exactly at the limit leaves it open.
    private func cursorReply(_ batch: ArraySlice<MongoDocument>, id: Int64, namespace: String, field: String = "firstBatch") -> MongoDocument {
        ["cursor": [field: .array(batch.map(MongoValue.document)), "id": .int64(id), "ns": .string(namespace)], "ok": .double(1)]
    }

    private func find(_ request: FakeServer.Request, _ name: String) async throws -> MongoDocument {
        let command = request.command
        if name == "slow" {
            let id = Int32(5000 + slowOperations.count + killedOperations.count)
            await withCheckedContinuation { slowOperations[id] = (request.connection, $0) }
            throw Failure(code: 11601, name: "Interrupted", message: "operation was interrupted")
        }
        if command["maxTimeMS"]?.integerValue == 1 { throw Failure(code: 50, name: "MaxTimeMSExpired", message: "operation exceeded time limit") }
        if let filter = command["filter"]?.documentValue, let key = filter.first?.key, key.hasPrefix("$"), key != "$and", key != "$or" {
            throw Failure(code: 2, name: "BadValue", message: "unknown top level operator: \(key)")
        }
        let instant = try snapshots.instant(of: command, collections)
        var documents = ((instant == nil ? collections : snapshots.frozen)[name] ?? [])[...]
        if let id = command["filter"]?.documentValue?["_id"] { documents = documents.filter { $0["_id"] == id }[...] }
        documents = documents.dropFirst(Int(command["skip"]?.integerValue ?? 0))
        if let limit = command["limit"]?.integerValue, limit > 0 { documents = documents.prefix(Int(limit)) }
        let size = Int(command["batchSize"]?.integerValue ?? 101)
        var reply = open(documents, size: size, namespace: "\(request.database).\(name)", collection: name, session: command["lsid"])
        if let instant, var cursor = reply["cursor"]?.documentValue {
            cursor["atClusterTime"] = instant
            reply["cursor"] = .document(cursor)
        }
        return reply
    }

    private func open(_ documents: ArraySlice<MongoDocument>, size: Int, namespace: String, collection: String, session: MongoValue? = nil) -> MongoDocument {
        let batch = documents.prefix(size), isOpen = batch.count == size
        if isOpen {
            lastCursor += 1
            cursors[lastCursor] = (collection, documents.dropFirst(size), session)
        }
        return cursorReply(batch, id: isOpen ? lastCursor : 0, namespace: namespace)
    }

    private func getMore(_ command: MongoDocument) throws -> MongoDocument {
        guard case .int64(let id) = command["getMore"] else { throw Failure(code: 14, name: "TypeMismatch", message: "getMore must be a long") }
        guard command["maxTimeMS"] == nil else { throw Failure(code: 2, name: "BadValue", message: "cannot set maxTimeMS on getMore command for a non-awaitData cursor") }
        guard let cursor = cursors[id] else { throw Failure(code: 43, name: "CursorNotFound", message: "cursor id \(id) not found") }
        guard command["collection"]?.stringValue == cursor.collection else {
            throw Failure(code: 13, name: "Unauthorized", message: "Requested getMore on a different namespace")
        }
        guard command["lsid"] == cursor.session else { throw Failure(code: 13, name: "Unauthorized", message: "Cannot run getMore on a cursor of another session") }
        try snapshots.admitMore(cursor.session)
        let size = Int(command["batchSize"]?.integerValue ?? 1000)
        let batch = cursor.rest.prefix(size), rest = cursor.rest.dropFirst(size)
        cursors[id] = batch.count == size ? (cursor.collection, rest, cursor.session) : nil
        return cursorReply(batch, id: cursors[id] == nil ? 0 : id, namespace: "shop.\(cursor.collection)", field: "nextBatch")
    }

    private func aggregate(_ request: FakeServer.Request, _ name: String) throws -> MongoDocument {
        guard let stages = request.command["pipeline"]?.arrayValue?.compactMap(\.documentValue), let cursor = request.command["cursor"]?.documentValue else {
            throw Failure(code: 9, name: "FailedToParse", message: "The 'cursor' option is required")
        }
        if stages.first?.first?.key == "$currentOp" {
            guard request.database == "admin", request.command.first?.value == 1 else { throw Failure(code: 73, name: "InvalidNamespace", message: "$currentOp") }
            let wanted = stages.last?["$match"]?.documentValue?["connectionId"]?.integerValue
            if let operations = try serviceOperations(stages) {
                return cursorReply(operations[...], id: 0, namespace: "admin.$cmd.aggregate")
            }
            let running = slowOperations.filter { wanted == Int64(connectionID($0.value.connection)) }
                .map { MongoDocument(dictionaryLiteral: ("type", "op"), ("opid", .int32($0.key)), ("connectionId", .int32(connectionID($0.value.connection)))) }
            return cursorReply(running[...], id: 0, namespace: "admin.$cmd.aggregate")
        }
        if stages.first?.first?.key == "$listSearchIndexes" {
            return cursorReply(try surroundings.searchIndexes(of: name)[...], id: 0, namespace: "\(request.database).\(name)")
        }
        if stages.first?.first?.key == "$changeStream" {
            lastCursor += 1
            cursors[lastCursor] = (name, [], nil)
            return cursorReply([], id: lastCursor, namespace: "\(request.database).\(name)")
        }
        let documents = collections[name] ?? []
        if stages.last?["$group"]?.documentValue?["n"] != nil {
            let result: [MongoDocument] = documents.isEmpty ? [] : [["_id": .null, "n": .int32(Int32(documents.count))]]
            return cursorReply(result[...], id: 0, namespace: "\(request.database).\(name)")
        }
        return open(documents[...], size: Int(cursor["batchSize"]?.integerValue ?? 101), namespace: "\(request.database).\(name)", collection: name)
    }

    // MARK: Writing

    private func write(_ command: MongoDocument, _ work: () throws -> MongoDocument) throws -> MongoDocument {
        guard role != .secondary else { throw Failure(code: 10107, name: "NotWritablePrimary", message: "not primary") }
        return try work()
    }

    private func insert(_ command: MongoDocument, _ name: String) throws -> MongoDocument {
        var count: Int32 = 0, errors: [MongoValue] = []
        let bypasses = command["bypassDocumentValidation"] == true
        guard !bypasses || surroundings.canBypassValidation else { throw Failure(code: 13, name: "Unauthorized", message: "not authorized to bypass validation") }
        for (index, value) in (command["documents"]?.arrayValue ?? []).enumerated() {
            guard var document = value.documentValue else { throw Failure(code: 14, name: "TypeMismatch", message: "documents") }
            if document["_id"] == nil { document = MongoDocument([.init(key: "_id", value: .objectID(.generate()))] + document.fields) }
            if collections[name]?.contains(where: { $0["_id"] == document["_id"] }) == true {
                errors.append([
                    "index": .int32(Int32(index)), "code": 11000, "errmsg": .string("E11000 duplicate key error collection: shop.\(name) index: _id_ dup key"),
                ])
            } else if let error = refusal(of: document, in: name, bypasses: bypasses) {
                errors.append(["index": .int32(Int32(index)), "code": .int32(error.code), "errmsg": .string(error.message)])
            } else {
                collections[name, default: []].append(document)
                count += 1
            }
            if !errors.isEmpty, command["ordered"] != false { break }
        }
        return errors.isEmpty ? ["n": .int32(count), "ok": .double(1)] : ["n": .int32(count), "ok": .double(1), "writeErrors": .array(errors)]
    }

    private func update(_ command: MongoDocument, _ name: String) throws -> MongoDocument {
        var matched: Int32 = 0, modified: Int32 = 0
        for entry in (command["updates"]?.arrayValue ?? []).compactMap(\.documentValue) {
            guard let index = collections[name]?.firstIndex(where: { $0["_id"] == entry["q"]?.documentValue?["_id"] }),
                  let old = collections[name]?[index], let change = entry["u"]?.documentValue else { continue }
            var new = old
            if let fields = change["$set"]?.documentValue {
                for field in fields { new[field.key] = field.value }
            } else {
                new = MongoDocument([.init(key: "_id", value: old["_id"] ?? .null)] + change.fields.filter { $0.key != "_id" })
            }
            matched += 1
            if new != old { modified += 1 }
            collections[name]?[index] = new
        }
        return ["n": .int32(matched), "nModified": .int32(modified), "ok": .double(1)]
    }

    private func delete(_ command: MongoDocument, _ name: String) throws -> MongoDocument {
        var count: Int32 = 0
        for entry in (command["deletes"]?.arrayValue ?? []).compactMap(\.documentValue) {
            guard let index = collections[name]?.firstIndex(where: { $0["_id"] == entry["q"]?.documentValue?["_id"] }) else { continue }
            collections[name]?.remove(at: index)
            count += 1
        }
        return ["n": .int32(count), "ok": .double(1)]
    }

    // MARK: Transactions
    // https://github.com/mongodb/specifications/blob/master/source/transactions/transactions.md

    private func admit(_ command: MongoDocument) throws {
        // A session without a transaction adds nothing here.
        guard let session = command["lsid"], command["autocommit"] != nil else {
            guard command["autocommit"] == nil, command["txnNumber"] == nil else { throw Failure(code: 72, name: "InvalidOptions", message: "needs lsid") }
            return
        }
        guard case .document(let id) = session, case .binary(let bytes, subtype: 4) = id["id"], bytes.count == 16, case .int64 = command["txnNumber"],
              command["autocommit"] == false else { throw Failure(code: 72, name: "InvalidOptions", message: "malformed transaction") }
        guard role != .standalone else {
            throw Failure(code: 20, name: "IllegalOperation", message: "Transaction numbers are only allowed on a replica set member or mongos")
        }
        if command["startTransaction"] == true {
            transaction = (session, collections)
        } else {
            guard transaction?.session == session else { throw Failure(code: 251, name: "NoSuchTransaction", message: "no such transaction") }
        }
    }

    private func finishTransaction(_ request: FakeServer.Request) throws -> MongoDocument {
        guard request.database == "admin", let transaction else { throw Failure(code: 251, name: "NoSuchTransaction", message: "no transaction") }
        if request.name == "abortTransaction" { collections = transaction.before } else { committedTransactions += 1 }
        self.transaction = nil
        return ["ok": .double(1)]
    }
}

/// Server side of SCRAM, from RFC 5802 section 3 and the MongoDB authentication specification.
struct ServerSCRAM {
    let serverFirst: Data
    var isProven = false
    private let clientFirstBare: String
    private let nonce: String
    private let salted: Data
    private let isSHA1: Bool

    init?(mechanism: String, user: FakeDatabase.User, clientFirst: Data) {
        let text = String(decoding: clientFirst, as: UTF8.self)
        guard text.hasPrefix("n,,") else { return nil }
        clientFirstBare = String(text.dropFirst(3))
        let fields = clientFirstBare.split(separator: ",")
        guard fields.count == 2, fields[0].dropFirst(2) == user.name.replacing("=", with: "=3D").replacing(",", with: "=2C") else { return nil }
        nonce = fields[1].dropFirst(2) + "server"
        isSHA1 = mechanism == "SCRAM-SHA-1"
        let iterations = 4096, salt = Data(repeating: 7, count: isSHA1 ? 16 : 28)
        let secret = isSHA1 ? Insecure.MD5.hash(data: Data("\(user.name):mongo:\(user.password)".utf8)).map { String(format: "%02x", $0) }.joined() : user.password
        salted = Self.pbkdf2(secret, salt, iterations, isSHA1: isSHA1)
        serverFirst = Data("r=\(nonce),s=\(salt.base64EncodedString()),i=\(iterations)".utf8)
    }

    /// The final message, or `nil` when the client does not know the password.
    func verify(clientFinal: Data) -> Data? {
        let text = String(decoding: clientFinal, as: UTF8.self)
        guard let split = text.range(of: ",p="), let proof = Data(base64Encoded: String(text[split.upperBound...])) else { return nil }
        let withoutProof = text[..<split.lowerBound]
        guard withoutProof == "c=biws,r=\(nonce)" else { return nil }
        let message = "\(clientFirstBare),\(String(decoding: serverFirst, as: UTF8.self)),\(withoutProof)"
        let stored = hash(hmac(salted, "Client Key"))
        let clientKey = Data(zip(proof, hmac(stored, message)).map { $0 ^ $1 })
        guard hash(clientKey) == stored else { return nil }
        return Data("v=\(hmac(hmac(salted, "Server Key"), message).base64EncodedString())".utf8)
    }

    private func hash(_ data: Data) -> Data { isSHA1 ? Data(Insecure.SHA1.hash(data: data)) : Data(SHA256.hash(data: data)) }

    private func hmac(_ key: Data, _ text: String) -> Data {
        let key = SymmetricKey(data: key), data = Data(text.utf8)
        return isSHA1 ? Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key)) : Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }

    private static func pbkdf2(_ secret: String, _ salt: Data, _ iterations: Int, isSHA1: Bool) -> Data {
        var output = [UInt8](repeating: 0, count: isSHA1 ? 20 : 32)
        let algorithm = isSHA1 ? kCCPRFHmacAlgSHA1 : kCCPRFHmacAlgSHA256
        _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.utf8.count, [UInt8](salt), salt.count,
                                 CCPseudoRandomAlgorithm(algorithm), UInt32(iterations), &output, output.count)
        return Data(output)
    }
}
