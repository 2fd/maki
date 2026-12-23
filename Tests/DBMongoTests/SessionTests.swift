import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMongo

struct SessionTests {
    @Test func handshake() async throws {
        let server = try await FakeDatabase().start()
        let session = try await connect(server, options: ["appName": "reports"])
        #expect(await session.serverInfo == ServerInfo(product: "MongoDB", version: "8.0.4"))
        #expect(await session.currentDatabase == "shop")
        #expect(await session.isAlive)

        // https://github.com/mongodb/specifications/blob/master/source/mongodb-handshake/handshake.md
        let hello = try #require(server.requests.first)
        #expect(hello.name == "isMaster" && hello.database == "admin" && hello.command["helloOk"] == true)
        let client = try #require(hello.command["client"]?.documentValue)
        #expect(client["application"] == ["name": "reports"])
        #expect(client["os"]?.documentValue?["type"] == "Darwin")
        #expect(client["driver"]?.documentValue?["name"] != nil && client["driver"]?.documentValue?["version"] != nil)
        #expect(hello.command["saslSupportedMechs"] == nil)
        #expect(server.protocolErrors.isEmpty)

        await session.close()
        #expect(await !session.isAlive)
        #expect(await failure({ try await session.ping() })?.kind == .connection)
    }

    private static let products: [(MongoDocument, String, String)] = [
        (["ferretdb": ["version": "v2.0.0"]], "FerretDB", "v2.0.0"), (["ferretdbVersion": "v1.24.0"], "FerretDB", "v1.24.0"), ([:], "MongoDB", "7.0"),
    ]
    @Test(arguments: products)
    func recognizesTheProduct(fields: MongoDocument, product: String, version: String) async throws {
        let database = FakeDatabase()
        await database.override("buildInfo", .reply(MongoDocument(fields.fields + [.init(key: "version", value: "7.0"), .init(key: "ok", value: 1)])))
        let session = try await connect(try await database.start())
        #expect(await session.serverInfo == ServerInfo(product: product, version: version))
    }

    @Test func refusesServersWithoutOpMsg() async throws {
        let database = FakeDatabase()
        await database.set(hello: ["maxWireVersion": 5])
        let server = try await database.start()
        #expect(await failure({ try await connect(server) })?.kind == .unsupported)
    }

    /// A server without TLS takes the handshake for a broken message and hangs up, as `mongod` does.
    @Test func preferFallsBackToPlaintext() async throws {
        let server = try await FakeDatabase().start()
        var config = ConnectionConfig.mongo([server.endpoint])
        config.tls = TLSConfig(mode: .prefer)
        let session = try await MongoSession.connect(config: config, purpose: .agent(readOnly: true), endpoint: server.endpoint,
                                                     tlsServerName: "db.example.com", connectTimeout: .seconds(10))
        try await session.ping()
        #expect(server.connectionCount == 2)
        config.tls = TLSConfig(mode: .require)
        #expect(await failure {
            try await MongoSession.connect(config: config, purpose: .agent(readOnly: true), endpoint: server.endpoint,
                                           tlsServerName: "db.example.com", connectTimeout: .seconds(10))
        } != nil)
    }

    @Test func silentServerTimesOut() async throws {
        let server = try await FakeServer { _ in .ignore }
        #expect(await failure({ try await connect(server, timeout: .milliseconds(300)) })?.kind == .timeout)
    }

    // MARK: Results

    @Test func gridOfDocuments() async throws {
        let id = try #require(MongoObjectID(hex: "65f1a0b2c3d4e5f601234567"))
        let uuid = Data((0..<16).map { UInt8($0) })
        let server = try await FakeDatabase(collections: ["mixed": [
            ["name": "Ana", "_id": .objectID(id), "age": 30, "tags": ["a", 1], "at": .date(milliseconds: 1_500), "big": .int64(5)],
            ["_id": "x", "age": .double(2.5), "price": .decimal128(try #require(MongoDecimal128("1.50"))), "name": .null],
            ["_id": 3, "blob": .binary(Data([1, 2]), subtype: 0), "uuid": .binary(uuid, subtype: 4), "re": .regex(pattern: "^a", options: "i"), "ok": true],
        ]]).start()
        let session = try await connect(server)
        let result = try #require(try await session.execute("db.mixed.find()", options: ExecuteOptions()).first)

        #expect(result.columns.map(\.name) == ["_id", "name", "age", "tags", "at", "big", "price", "blob", "uuid", "re", "ok"])
        #expect(result.columns.map(\.typeName) == ["objectId | string | int", "string", "int | double", "array", "date", "long", "decimal",
                                                   "binData", "uuid", "regex", "bool"])
        #expect(result.columns.map(\.kind) == [.other, .text, .decimal, .json, .temporal, .integer, .decimal, .binary, .uuid, .other, .boolean])
        #expect(result.rows[0] == [.text("65f1a0b2c3d4e5f601234567"), .text("Ana"), .int(30), .json(#"["a",1]"#), .temporal("1970-01-01T00:00:01.500Z"),
                                   .int(5), .null, .null, .null, .null, .null])
        #expect(result.rows[1] == [.text("x"), .null, .double(2.5), .null, .null, .null, .decimal("1.50"), .null, .null, .null, .null])
        #expect(result.rows[2] == [.int(3), .null, .null, .null, .null, .null, .null, .bytes(Data([1, 2])), .text("00010203-0405-0607-0809-0a0b0c0d0e0f"),
                                   .json(#"{"$regularExpression":{"pattern":"^a","options":"i"}}"#), .bool(true)])
        // Complete, in the original order, and without losing that 5 was an int64 (DOC-3).
        let documents = try #require(result.documents)
        #expect(documents.count == 3 && !result.isTruncated)
        #expect(try MongoDocument(extendedJSON: documents[0])["big"] == .int64(5))
        #expect(documents[0].hasPrefix(#"{"name":"Ana","_id":{"$oid""#))
    }

    @Test func fieldsWithoutEndDoNotFillTheMemory() async throws {
        let server = try await FakeDatabase(collections: ["wide": (0..<40).map { row in
            MongoDocument((0..<50).map { .init(key: "field \(row * 50 + $0)", value: 1) })
        }]).start()
        let result = try #require(try await connect(server).execute("db.wide.find()", options: ExecuteOptions()).first)
        #expect(result.columns.count == 500 && result.rows.allSatisfy { $0.count == 500 } && result.notices.count == 1)
    }

    @Test func otherCommands() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<5)]).start()
        let session = try await connect(server)
        let text = """
            db.users.countDocuments({}); db.users.distinct("name"); show collections; show dbs; db.users.find().explain();
            {buildInfo: 1}; db.empty.countDocuments({}); db.users.estimatedDocumentCount()
            """
        let results = try await session.execute(text, options: ExecuteOptions(rowLimit: 2))
        #expect(results.count == 8)
        #expect(results[0].columns.map(\.name) == ["count"] && results[0].rows == [[.int(5)]] && !results[0].isTruncated)
        #expect(results[1].columns.map(\.name) == ["name"] && results[1].rows == [[.text("name 0")], [.text("name 1")]] && results[1].isTruncated)
        #expect(results[2].rows == [[.text("users"), .text("collection")]])
        #expect(results[3].rows == [[.text("shop")], [.text("admin")]])
        #expect(results[4].documents == [#"{"queryPlanner":{"winningPlan":{"stage":"COLLSCAN"}},"ok":1.0}"#])
        #expect(results[5].rows.first?.first == .text("8.0.4"))
        #expect(results[6].rows == [[.int(0)]])
        #expect(results[7].rows == [[.int(5)]])
        #expect(server.commands.filter { $0.first?.key == "listDatabases" }.allSatisfy { $0["$db"] == "admin" })
        #expect(server.protocolErrors.isEmpty)
    }

    /// What is sent is the parsed tree, with nothing changed but the options about transport (RO-7).
    @Test func sendsTheParsedCommand() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server)
        let text = #"db.users.find({_id: 1}, {name: 1}).sort({name: -1}).limit(5)"#
        _ = try await session.execute(text, options: ExecuteOptions(rowLimit: 10, timeout: .seconds(9)))
        var sent = try #require(server.commands.first)
        #expect(sent["$db"] == "shop" && sent["batchSize"] == 11)
        let limit = try #require(sent["maxTimeMS"]?.integerValue)
        #expect((8000...9000).contains(limit))
        for option in ["$db", "batchSize", "maxTimeMS"] { sent[option] = nil }
        #expect(sent == (try MongoQueryParser.parse(text)).body)
    }

    // MARK: Cursors

    @Test func readsEveryBatch() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<2500)]).start()
        let session = try await connect(server)
        let result = try #require(try await session.execute("db.users.find()", options: ExecuteOptions()).first)
        #expect(result.rows.count == 2500 && result.rows.last?.first == .int(2499) && !result.isTruncated)
        let names = server.commands.compactMap { $0.first?.key }
        #expect(names == ["find", "getMore", "getMore", "getMore"])
    }

    @Test func limitCutsTheCursorAndKeepsTheSession() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<2500)])
        let server = try await database.start()
        let session = try await connect(server)
        for method in ["find()", "aggregate([])", "find().batchSize(7)"] {
            let result = try #require(try await session.execute("db.users.\(method)", options: ExecuteOptions(rowLimit: 20)).first)
            #expect(result.rows.count == 20 && result.documents?.count == 20 && result.isTruncated)
            #expect(await database.openCursors == 0)
        }
        try await session.ping()
        #expect(server.connectionCount == 1)
        #expect(server.commands.last { $0.first?.key == "killCursors" }?["killCursors"] == "users")
    }

    @Test(arguments: [(19, true), (20, false), (21, false)])
    func limitAtTheEdge(limit: Int, isTruncated: Bool) async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<20)])
        let session = try await connect(try await database.start())
        let result = try #require(try await session.execute("db.users.find()", options: ExecuteOptions(rowLimit: limit)).first)
        #expect(result.rows.count == min(limit, 20) && result.isTruncated == isTruncated)
        #expect(await database.openCursors == 0)
    }

    @Test func limitZero() async throws {
        let session = try await connect(try await FakeDatabase(collections: ["users": documents(0..<20)]).start())
        let result = try #require(try await session.execute("db.users.find()", options: ExecuteOptions(rowLimit: 0)).first)
        #expect(result.rows.isEmpty && result.isTruncated)
        #expect(try await session.execute("db.users.countDocuments({})", options: ExecuteOptions(rowLimit: 0)).first?.rows == [[.int(20)]])
    }

    @Test(.timeLimit(.minutes(1))) func endlessCursorsStop() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        let result = try #require(try await session.execute("db.users.aggregate([{$changeStream: {}}])", options: ExecuteOptions()).first)
        #expect(result.rows.isEmpty && result.notices.count == 1)
        #expect(await database.openCursors == 0)
    }

    // MARK: Writes and errors

    @Test func writes() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        let results = try await session.execute("""
            db.users.insertMany([{_id: 1, a: 1}, {_id: 2, a: 1}])
            db.users.updateOne({_id: 1}, {$set: {a: 2}})
            db.users.updateOne({_id: 1}, {$set: {a: 2}})
            db.users.deleteOne({_id: 2})
            """, options: ExecuteOptions())
        #expect(results.map(\.affectedRows) == [2, 1, 0, 1])
        #expect(results.map(\.commandTag) == ["2 inserted", "1 matched, 1 modified", "1 matched, 0 modified", "1 deleted"])
        #expect(await database.collections["users"] == [["_id": 1, "a": 2]])
    }

    @Test func upsertsAndUnconfirmedWrites() async throws {
        let database = FakeDatabase()
        // https://www.mongodb.com/docs/manual/reference/command/update/#output
        await database.override("update", .reply(["ok": 1, "n": 1, "nModified": 0, "upserted": [["index": 0, "_id": 9]],
                                                  "writeConcernError": ["code": 64, "errmsg": "waiting for replication timed out"]]))
        let session = try await connect(try await database.start())
        let result = try #require(try await session.execute("db.a.updateOne({_id: 9}, {$set: {b: 1}}, {upsert: true})", options: ExecuteOptions()).first)
        #expect(result.affectedRows == 1 && result.commandTag == "0 matched, 0 modified, 1 upserted")
        #expect(result.notices.first?.contains("waiting for replication timed out") == true)
    }

    @Test func serverErrors() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<2)]).start()
        let session = try await connect(server)
        #expect(await failure { try await session.execute("db.users.find({$bad: 1})", options: ExecuteOptions()) }
            == .server(ServerError(message: "unknown top level operator: $bad", code: "BadValue")))
        #expect(await failure { try await session.execute("db.users.insertMany([{_id: 7}, {_id: 1}])", options: ExecuteOptions()) }
            == .server(ServerError(message: "E11000 duplicate key error collection: shop.users index: _id_ dup key", code: "DuplicateKey",
                                   detail: "1 document was written.")))
        #expect(await failure({ try await session.execute("db.$x.find(", options: ExecuteOptions()) })?.kind == .syntax)
        #expect(server.commands.count == 2)
    }

    @Test func aLaterStatementFails() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        #expect(await failure({
            try await session.execute("db.users.insertOne({_id: 1}); db.users.find({$bad: 1}); db.users.insertOne({_id: 2})", options: ExecuteOptions())
        })?.kind == .server)
        #expect(await database.collections["users"]?.count == 1)
    }

    // MARK: Databases and structure

    /// The first value of a repeated name counts, also when it is null.
    @Test func repeatedFields() async throws {
        let repeated = MongoDocument([.init(key: "_id", value: 1), .init(key: "a", value: .null), .init(key: "a", value: 5)])
        let session = try await connect(try await FakeDatabase(collections: ["users": [["_id": 0, "a": 4], repeated]]).start())
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows == [[.int(0), .int(4)], [.int(1), .null]])
    }

    @Test func databases() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<2)]).start()
        let session = try await connect(server, database: nil)
        #expect(await session.currentDatabase == "test")
        #expect(try await session.listDatabases() == ["admin", "shop"])
        #expect(try await session.listSchemas().isEmpty)
        try await session.useDatabase("other")
        _ = try await session.execute("db.users.find()", options: ExecuteOptions())
        #expect(server.commands.last?["$db"] == "other")
        for name in ["", "a b", "a.b", "a$b", "a/b", String(repeating: "x", count: 64)] {
            #expect(await failure({ try await session.useDatabase(name) })?.kind == .unsupported)
        }
        #expect(await session.currentDatabase == "other")
    }

    @Test func objects() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3), "system.views": [], "Orders": []])
        await database.addView("active", documents(0..<1))
        let session = try await connect(try await database.start())
        let objects = try await session.listObjects(schema: nil)
        #expect(objects.map(\.ref) == [ObjectRef(name: "Orders", kind: .collection), ObjectRef(name: "active", kind: .view), ObjectRef(name: "users", kind: .collection)])
        #expect(objects.map(\.estimatedRows) == [0, nil, 3])
    }

    @Test func structure() async throws {
        let database = FakeDatabase(collections: ["users": [["_id": 1, "email": "a@b.c", "age": 3], ["_id": 2, "email": .null, "age": .int64(4), "city": "x"]], "empty": []])
        // https://www.mongodb.com/docs/manual/reference/command/listIndexes/#output
        await database.set(indexes: [
            ["v": 2, "key": ["email": 1, "age": -1], "name": "email_1_age_-1", "unique": true, "partialFilterExpression": ["age": ["$gt": 5]]],
            ["v": 2, "key": ["_fts": "text", "_ftsx": 1], "name": "bio_text", "weights": ["bio": 1], "default_language": "english"],
            ["v": 2, "key": ["city": 1], "name": "city_1", "sparse": true],
        ], of: "users")
        await database.addView("active", [["_id": 1, "email": "x"]])
        let session = try await connect(try await database.start())

        let users = try await session.describe(ObjectRef(name: "users", kind: .collection))
        #expect(users.columns.map(\.name) == ["_id", "email", "age", "city"])
        #expect(users.columns.map(\.typeName) == ["int", "string", "int | long", "string"])
        #expect(users.columns.map(\.isPrimaryKey) == [true, false, false, false] && users.identityColumns == ["_id"])
        #expect(users.indexes == [
            IndexInfo(name: "_id_", columns: ["_id"], isUnique: true, isPrimary: true, method: "btree"),
            IndexInfo(name: "email_1_age_-1", columns: ["email", "age"], isUnique: true, method: "btree", predicate: #"{"age":{"$gt":5}}"#),
            IndexInfo(name: "bio_text", columns: ["bio"], method: "text"),
            IndexInfo(name: "city_1", columns: ["city"], method: "btree", predicate: "sparse"),
        ])
        #expect(users.ddl?.contains(#"db.users.createIndex({city: 1}, {name: "city_1", sparse: true})"#) == true)

        let empty = try await session.describe(ObjectRef(name: "empty", kind: .collection))
        #expect(empty.columns.map(\.typeName) == ["objectId"] && empty.identityColumns == ["_id"])

        let view = try await session.describe(ObjectRef(name: "active", kind: .view))
        #expect(view.ref.kind == .view && view.identityColumns.isEmpty && view.indexes.isEmpty)
        #expect(view.ddl == #"db.createView("active", "users", [{$match: {active: true}}])"#)

        #expect(await failure({ try await session.describe(ObjectRef(name: "nope", kind: .collection)) }) == .server(ServerError(message: "The collection “nope” does not exist.", code: "NamespaceNotFound")))
    }

    /// Old and new documents may have different fields.
    @Test func structureLooksAtBothEnds() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<300)]).start()
        _ = try await connect(server).describe(ObjectRef(name: "users", kind: .collection))
        let finds = server.commands.filter { $0.first?.key == "find" }
        #expect(finds.count == 2 && finds.last?["sort"] == ["_id": -1])
    }

    @Test func browsing() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<50)]).start()
        let session = try await connect(server)
        let object = ObjectRef(name: "users", kind: .collection)
        let page = try await session.browse(BrowseRequest(object: object, sort: [SortOrder(column: "name", ascending: false)], offset: 10, limit: 5))
        #expect(page.rows.map(\.first) == [.int(10), .int(11), .int(12), .int(13), .int(14)] && page.documents?.count == 5)
        #expect(server.commands.last?.body == ["find": "users", "filter": [:], "sort": ["name": -1], "skip": .int64(10), "limit": .int64(5), "batchSize": 6])

        #expect(try await session.count(object, filter: .none) == RowCount(value: 50, isEstimate: true))
        #expect(try await session.count(object, filter: .raw("{name: 1}")) == RowCount(value: 50, isEstimate: false))
        #expect(server.commands.last?["pipeline"]?.arrayValue?.first == ["$match": ["name": 1]])
        #expect(try await session.count(ObjectRef(name: "none", kind: .collection), filter: .raw("{a: 1}")) == RowCount(value: 0, isEstimate: false))
    }
}
