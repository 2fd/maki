import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMongo

/// Cancellation (ENG-3), lost connections (ENG-4) and protocol errors.
@Suite(.timeLimit(.minutes(1)))
struct InterruptionTests {
    private static let slow = "db.slow.find()"

    // MARK: Cancelling

    @Test func cancelStopsTheWorkInTheServer() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        let server = try await database.start()
        let session = try await connect(server)
        let query = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(await database.killedOperations.count == 1)

        // The same connection goes on.
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 3)
        #expect(server.requests.last?.connection == 0)
        let lookup = try #require(server.commands.first { $0["pipeline"] != nil })
        #expect(lookup["pipeline"] == [["$currentOp": [:]], ["$match": ["connectionId": .int64(100)]]])
    }

    @Test func cancellingTheTaskDoesTheSame() async throws {
        let database = FakeDatabase()
        let server = try await database.start()
        let session = try await connect(server)
        let query = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        query.cancel()
        #expect(await query.value == .cancelled)
        #expect(await database.killedOperations.count == 1)
        try await session.ping()
        #expect(server.requests.last?.connection == 0)
    }

    @Test func routersNeedTheirLocalOperations() async throws {
        let database = FakeDatabase(role: .mongos)
        let server = try await database.start()
        let session = try await connect(server)
        let query = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(server.commands.first { $0["pipeline"] != nil }?["pipeline"]?.arrayValue?.first == ["$currentOp": ["localOps": true]])
    }

    /// Without permission or support for `$currentOp`, hanging up stops the work. The next statement connects again.
    @Test func cancelWithoutKillOp() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.override("aggregate", .reply(["ok": 0, "code": 13, "codeName": "Unauthorized", "errmsg": "not authorized"]))
        let session = try await connect(try await database.start())
        let query = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(await !session.isAlive)
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 3)
    }

    /// Another server behind the same address may have a connection with the same number.
    @Test func neverKillsInAnotherServer() async throws {
        let database = FakeDatabase()
        let server = try await database.start()
        let session = try await connect(server)
        let query = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await database.set(hello: ["topologyVersion": ["processId": .objectID(.generate()), "counter": .int64(0)]])
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(await database.killedOperations.isEmpty)
        #expect(!server.commands.contains { $0["pipeline"] != nil })
    }

    @Test func aStoppedWriteIsUnknown() async throws {
        let database = FakeDatabase()
        await database.override("update", .ignore)
        let session = try await connect(try await database.start())
        let query = Task { await failure { try await session.execute("db.a.updateMany({}, {$set: {b: 1}})", options: ExecuteOptions()) } }
        try await Task.sleep(for: .milliseconds(100))
        await session.cancel()
        #expect(await query.value?.kind == .outcomeUnknown)

    }

    /// Outside a transaction, nothing undoes the first documents. Time limits, failovers, shutdowns, and what a router says
    /// when it loses a shard.
    @Test(arguments: [50, 262, 11600, 11601, 11602, 91, 189, 6, 7, 89, 9001] as [Int32]) func writesThatStopHalfway(_ code: Int32) async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        func update() async -> DBError? { await failure { try await session.execute("db.a.updateMany({}, {$inc: {b: 1}})", options: ExecuteOptions()) } }
        await database.override("update", .reply(["ok": 0, "code": .int32(code), "codeName": "Stopped", "errmsg": "it stopped"]))
        #expect(await update() == .outcomeUnknown("The write stopped before its end: it stopped (Stopped). What it had already changed stays changed."))

        // A router answers this way, with what the other shards did. It can also come after an error of another kind.
        let stopped: MongoValue = ["index": 0, "code": .int32(code), "codeName": "Stopped", "errmsg": "it stopped"]
        let duplicate: MongoValue = ["index": 0, "code": 11000, "errmsg": "E11000 duplicate key"]
        for errors: MongoValue in [[stopped], [duplicate, stopped]] {
            await database.override("update", .reply(["ok": 1, "n": 5000, "nModified": 4999, "writeErrors": errors]))
            #expect(await update()
                == .outcomeUnknown("The write stopped before its end: it stopped (Stopped). At least 4999 documents were changed, and they stay changed."))
        }
        await database.override("update", .reply(["ok": 1, "n": 1, "writeErrors": [stopped]]))
        #expect(await update()?.message.contains("At least 1 document was changed") == true)
        #expect(await session.isAlive)
    }

    /// The server says exactly what these did.
    @Test func otherWriteErrorsAreCertain() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        for (code, name) in [(11000, "DuplicateKey"), (121, "DocumentValidationFailure")] as [(Int32, String)] {
            await database.override("update", .reply(["ok": 1, "n": 2, "nModified": 2, "writeErrors": [["index": 0, "code": .int32(code), "codeName": .string(name), "errmsg": "no"]]]))
            #expect(await failure { try await session.execute("db.a.updateMany({}, {$inc: {b: 1}})", options: ExecuteOptions()) }
                == .server(ServerError(message: "no", code: name, detail: "2 documents were written.")))
        }
    }

    @Test func hostileCountsDoNotCrash() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        for extra: MongoDocument in [[:], ["writeErrors": [["code": 50, "errmsg": "stopped"]]]] {
            let counts: MongoDocument = ["ok": 1, "n": .int64(.min), "nModified": .int64(.max), "upserted": [["index": 0, "_id": 1]]]
            await database.override("update", .reply(MongoDocument(counts.fields + extra.fields)))
            _ = try? await session.execute("db.a.updateMany({}, {$inc: {b: 1}})", options: ExecuteOptions())
        }
        try await session.ping()
    }

    @Test func cancelWithoutWorkDoesNothing() async throws {
        let session = try await connect(try await FakeDatabase().start())
        await session.cancel()
        try await session.ping()
        #expect(await session.isAlive)
    }

    @Test func waitingCallsCanBeCancelled() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        let first = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        let second = Task { await failure { try await session.listDatabases() } }
        try await Task.sleep(for: .milliseconds(30))
        second.cancel()
        #expect(await second.value == .cancelled)
        #expect(await database.killedOperations.isEmpty)
        await session.cancel()
        #expect(await first.value == .cancelled)
    }

    /// Calls run one at a time: replies never reach the wrong caller.
    @Test func concurrentCallsDoNotMix() async throws {
        let database = FakeDatabase(collections: Dictionary(uniqueKeysWithValues: (0..<20).map { ("c\($0)", documents($0..<$0 + 1)) }))
        let session = try await connect(try await database.start())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let result = try await session.execute("db.c\(index).find()", options: ExecuteOptions()).first
                    #expect(result?.rows.first?.first == .int(Int64(index)))
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: Time limits

    @Test func theServerAppliesTheLimit() async throws {
        let server = try await FakeDatabase().start()
        let session = try await connect(server)
        let error = await failure { try await session.execute("db.users.find().maxTimeMS(1)", options: ExecuteOptions(timeout: .seconds(30))) }
        #expect(error?.kind == .timeout)
        // The limit that the user wrote stays.
        #expect(server.commands.last?["maxTimeMS"] == 1)
        #expect(await session.isAlive)
    }

    @Test func theClientAppliesItWhenTheServerDoesNot() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        let start = ContinuousClock.now
        let error = await failure { try await session.execute(Self.slow, options: ExecuteOptions(timeout: .milliseconds(200))) }
        #expect(error?.kind == .timeout)
        #expect(start.duration(to: .now) < .seconds(5))
        #expect(await database.killedOperations.count == 1)
        try await session.ping()
    }

    // MARK: Lost connections

    @Test func droppedAfterSending() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.override("find", .hangUp)
        await database.override("insert", .hangUp)
        let server = try await database.start()
        let session = try await connect(server)
        for text in ["db.users.find()", "db.users.insertOne({_id: 9})"] {
            #expect(await failure { try await session.execute(text, options: ExecuteOptions()) }?.kind == .outcomeUnknown)
            #expect(await !session.isAlive)
        }
        // Nothing was sent twice.
        #expect(server.commands.compactMap { $0.first?.key } == ["find", "insert"])
        // Reads of the app itself say what happened.
        #expect(await failure { try await session.browse(BrowseRequest(object: ObjectRef(name: "users"))) }?.kind == .connection)
    }

    @Test func connectsAgainBeforeSending() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server)
        try await session.useDatabase("other")
        server.dropConnections()
        try await eventually { await !session.isAlive }
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 3)
        #expect(server.connectionCount == 2)
        #expect(await session.currentDatabase == "other")
        #expect(server.commands.last?["$db"] == "other")
    }

    /// A request of an agent has its own session and never another one (RO-8).
    @Test func agentSessionsDoNotConnectAgain() async throws {
        let server = try await FakeDatabase().start()
        let session = try await connect(server, purpose: .agent(readOnly: false))
        server.dropConnections()
        try await eventually { await !session.isAlive }
        #expect(await failure { try await session.execute("db.users.find()", options: ExecuteOptions()) }?.kind == .connection)
        #expect(server.connectionCount == 1)
    }

    @Test func cursorsDoNotSurviveADrop() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<500)])
        await database.override("getMore", .hangUp)
        let server = try await database.start()
        let session = try await connect(server)
        #expect(await failure { try await session.execute("db.users.find()", options: ExecuteOptions()) }?.kind == .outcomeUnknown)
        #expect(server.connectionCount == 1)
    }

    /// An error in the middle of a result is an error of the server, and the session goes on.
    @Test func errorBetweenBatches() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<500)])
        await database.override("getMore", .reply(["ok": 0, "code": 43, "codeName": "CursorNotFound", "errmsg": "cursor id 1 not found"]))
        let session = try await connect(try await database.start())
        #expect(await failure { try await session.execute("db.users.find()", options: ExecuteOptions()) }
            == .server(ServerError(message: "cursor id 1 not found", code: "CursorNotFound")))
        #expect(await session.isAlive)
    }

    @Test func closeEndsARunningCall() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        let query = Task { await failure { try await session.execute(Self.slow, options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await session.close()
        #expect(await query.value?.kind == .outcomeUnknown)
        #expect(await failure { try await session.ping() }?.kind == .connection)
    }

    // MARK: Protocol errors

    static let garbage: [(String, @Sendable (Int32) throws -> [UInt8])] = [
        ("text", { _ in Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8) }),
        ("huge length", { FakeServer.littleEndian(.max) + FakeServer.littleEndian(1) + FakeServer.littleEndian($0) + FakeServer.littleEndian(2013) }),
        ("reply to another command", { try FakeServer.message(["ok": 1], responseTo: $0 &+ 1) }),
        ("announces more", { try FakeServer.message(["ok": 1], responseTo: $0, flags: 2) }),
        ("no status", { try FakeServer.message(["cursor": 1], responseTo: $0).dropLast(3) + [0, 0, 1] }),
    ]

    @Test(arguments: garbage.indices) func garbageClosesTheConnection(_ index: Int) async throws {
        let bytes = Self.garbage[index].1
        let database = FakeDatabase()
        await database.override("find", .raw { (try? bytes($0)) ?? [] })
        let session = try await connect(try await database.start())
        #expect(await failure { try await session.execute("db.users.find()", options: ExecuteOptions()) }?.kind == .protocolViolation)
        #expect(await !session.isAlive)
        await database.override("find", nil)
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.isEmpty == true)
    }

    static let brokenCursors: [MongoDocument] = [
        ["ok": 1, "cursor": ["id": 0, "ns": "a.b", "firstBatch": [1, 2]]],
        ["ok": 1, "cursor": ["id": 5, "ns": "a.b", "firstBatch": [["_id": 1]]]],
    ]

    @Test(arguments: brokenCursors) func malformedCursorsCloseTheConnection(_ reply: MongoDocument) async throws {
        let database = FakeDatabase()
        await database.override("find", .reply(reply))
        await database.override("getMore", .reply(["ok": 1, "cursor": "none"]))
        let session = try await connect(try await database.start())
        #expect(await failure { try await session.execute("db.users.find()", options: ExecuteOptions()) }?.kind == .protocolViolation)
        #expect(await !session.isAlive)
    }
}
