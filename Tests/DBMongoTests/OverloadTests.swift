import DBCore
import DBLanguage
import Testing
@testable import DBMongo

/// What the labels of an error say about what was done: https://www.mongodb.com/docs/atlas/overload-errors/
@Suite(.timeLimit(.minutes(1)))
struct OverloadTests {
    private static let update = "db.a.updateMany({}, {$inc: {b: 1}})"
    private static let rejected: MongoDocument = [
        "ok": 0, "errmsg": "Request rejected: ingress operation rate limit exceeded", "code": 463, "codeName": "IngressOperationRateLimitExceeded",
        "errorLabels": ["SystemOverloadedError", "RetryableError", "NoWritesPerformed"],
    ]
    private static let tooMuchWork = "The server has too much work. Nothing was written. Try again in a moment."

    private func result(of text: String, _ reply: MongoDocument, role: FakeDatabase.Role = .standalone) async throws -> DBError? {
        let database = FakeDatabase(role: role)
        for command in ["update", "find"] { await database.override(command, .reply(reply)) }
        let session = try await connect(try await database.start())
        return await failure { try await session.execute(text, options: ExecuteOptions()) }
    }

    @Test(arguments: [update, "db.a.find()"]) func aRefusedCommandDidNothing(text: String) async throws {
        #expect(try await result(of: text, Self.rejected) == .server(ServerError(message: "Request rejected: ingress operation rate limit exceeded",
                                                                                   code: "IngressOperationRateLimitExceeded", hint: Self.tooMuchWork)))
    }

    /// The label alone does not say that the command did not start.
    @Test func tooMuchWorkInTheMiddleOfAWrite() async throws {
        var reply = Self.rejected
        reply["errorLabels"] = ["SystemOverloadedError"]
        #expect(try await result(of: Self.update, reply)?.kind == .outcomeUnknown)
        #expect(try await result(of: "db.a.find()", reply)?.kind == .server)
    }

    /// The same code without the label ends a write halfway.
    @Test func aWriteThatDidNotStart() async throws {
        let stopped: MongoDocument = ["ok": 0, "code": 189, "codeName": "PrimarySteppedDown", "errmsg": "stepped down", "errorLabels": ["RetryableWriteError", "NoWritesPerformed"]]
        guard case .server(let error)? = try await result(of: Self.update, stopped) else { Issue.record("another error"); return }
        #expect(error.hint?.contains("Nothing was written.") == true && error.hint?.contains("not the primary") == true)

        // In the middle of a reply that succeeds.
        var partial: MongoDocument = ["ok": 1, "n": 0, "nModified": 0, "writeErrors": [["index": 0, "code": 91, "errmsg": "shutting down"]], "errorLabels": ["NoWritesPerformed"]]
        guard case .server(let error)? = try await result(of: Self.update, partial) else { Issue.record("another error"); return }
        #expect(error.hint?.hasSuffix("Nothing was written.") == true)
        // The label is wrong: the numbers say otherwise.
        partial["nModified"] = 3
        #expect(try await result(of: Self.update, partial)?.kind == .outcomeUnknown)
    }

    private static let changes = ChangeSet(object: ObjectRef(name: "users", kind: .collection), columns: [], changes: [.insertDocument(json: "{}"), .insertDocument(json: "{}")])

    /// The transaction is still open in the server, with its locks.
    @Test func aCommitThatDidNotStart() async throws {
        let database = FakeDatabase(role: .primary), server = try await database.start(), session = try await connect(server)
        await database.override("commitTransaction", .reply(Self.rejected))
        guard case .server(let error) = await failure({ try await session.apply(Self.changes) }) else { Issue.record("another error"); return }
        #expect(error.hint == Self.tooMuchWork)
        #expect(server.commands.last?.first?.key == "abortTransaction")
        #expect(await database.collections["users", default: []].isEmpty)
    }

    @Test(arguments: [["SystemOverloadedError"], ["NoWritesPerformed", "UnknownTransactionCommitResult"]]) func aCommitThatNobodyKnows(labels: [String]) async throws {
        let database = FakeDatabase(role: .primary), session = try await connect(try await database.start())
        var reply = Self.rejected
        reply["errorLabels"] = .array(labels.map(MongoValue.string))
        await database.override("commitTransaction", .reply(reply))
        #expect(await failure { try await session.apply(Self.changes) }?.kind == .outcomeUnknown)
    }

    /// A wrong password would look the same, and the user would change a good one.
    @Test func tooMuchWorkAtTheLogin() async throws {
        let database = FakeDatabase(user: .init())
        await database.override("saslStart", .reply(Self.rejected))
        let server = try await database.start()
        #expect(await failure { try await connect(server, username: "ana", password: "hunter2", database: nil) } == MongoLogin.tooMuchWork)
    }

    /// `killOp` in a router does not reach the shards when what it stops is a write.
    @Test(arguments: [FakeDatabase.Role.mongos, .primary]) func aStoppedWriteInAShardedCluster(role: FakeDatabase.Role) async throws {
        let database = FakeDatabase(role: role)
        let server = try await FakeServer { request in
            guard request.name == "update" else { return await database.handle(request) }
            while await database.killedOperations.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            return .reply(["ok": 0, "code": 11601, "codeName": "Interrupted", "errmsg": "operation was interrupted"])
        }
        await database.override("aggregate", .reply(["ok": 1, "cursor": ["id": .int64(0), "ns": "admin.$cmd.aggregate", "firstBatch": [["opid": 1]]]]))
        let session = try await connect(server)
        let query = Task { await failure { try await session.execute(Self.update, options: ExecuteOptions()) } }
        try await eventually { server.commands.contains { $0["update"] != nil } }
        await session.cancel()
        let error = await query.value
        #expect(error?.kind == .outcomeUnknown && error?.message.contains("shards of the cluster may still be working") == (role == .mongos))
    }
}
