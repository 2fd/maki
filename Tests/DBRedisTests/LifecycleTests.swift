import DBCore
import DBRedis
import Foundation
import Testing

@Suite("Redis: life of a session", .timeLimit(.minutes(1)))
struct LifecycleTests {
    // MARK: Cancelling and timeouts

    @Test func `Cancelling stops a command that waits and the session goes on`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect(database: "4")
        server.on("BLPOP", .silence)
        let running = Task { try await session.run("BLPOP q 100") }
        try await server.waitFor("BLPOP")
        await session.cancel()
        #expect(await failure { try await running.value } == .cancelled)
        #expect(await session.isAlive == false, "the connection had to close")
        #expect(try await session.run("PING").texts == [["PONG"]])
        #expect(await session.isAlive)
        #expect(server.log.suffix(5).contains(["SELECT", "4"]))
    }

    @Test func `Cancelling the calling task is the same`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("BLPOP", .silence)
        let running = Task { try await session.run("BLPOP q 100") }
        try await server.waitFor("BLPOP")
        running.cancel()
        #expect(await failure { try await running.value } == .cancelled)
        try await session.ping()
    }

    @Test func `Cancelling reaches the calls that wait for their turn`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("BLPOP", .silence)
        let running = Task { try await session.run("BLPOP q 100") }
        try await server.waitFor("BLPOP")
        let waiting = Task { try await session.run("SET k v") }
        try await Task.sleep(for: .milliseconds(100))
        await session.cancel()
        #expect(await failure { try await running.value } == .cancelled)
        #expect(await failure { try await waiting.value } == .cancelled)
        #expect(server.keyspace["k"] == nil)
    }

    @Test func `Cancelling with nothing running changes nothing`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        await session.cancel()
        try await session.ping()
        #expect(server.connectionCount == 1)
    }

    @Test func `A timeout ends the command and the session goes on`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("GET", .silence)
        #expect(await failure { try await session.run("GET k", timeout: .milliseconds(200)) }?.isTimeout == true)
        #expect(try await session.run("PING").texts == [["PONG"]])
    }

    @Test func `Calls at the same time run one by one`() async throws {
        let server = try await FakeRedis()
        for number in 0..<50 { server.keyspace.put("k\(number)", .string(bytes("v\(number)"))) }
        let session = try await server.connect()
        try await withThrowingTaskGroup(of: (Int, ResultSet).self) { group in
            for number in 0..<50 { group.addTask { (number, try await session.run("GET k\(number)")) } }
            for try await (number, result) in group { #expect(result.texts == [["v\(number)"]]) }
        }
        #expect(server.connectionCount == 1)
    }

    // MARK: Dropped connections

    @Test(arguments: ["", "$100\r\npartial"])
    func `Losing the connection after sending leaves the outcome unknown`(partial: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("SET", .hangUp(after: bytes(partial)))
        #expect(await failure { try await session.run("SET k v") }?.isOutcomeUnknown == true)
        #expect(await failure { try await session.mutate(.setString(key: bytes("k"), value: bytes("w"))) }?.isOutcomeUnknown == true)
        #expect(server.names.count { $0 == "SET" } == 2, "never sent twice")
        server.on("SET", nil)
        _ = try await session.run("SET k again")
        #expect(server.keyspace["k"]?.value == .string(bytes("again")))
    }

    @Test func `Losing the connection while reading keys is only a connection error`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("SCAN", .hangUp(after: Data()))
        #expect(await failure { try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) }?.isConnection == true)
    }

    @Test func `Reconnects before sending, to the same database`() async throws {
        let server = try await FakeRedis(.init(password: "secret"))
        let session = try await server.connect(password: "secret")
        _ = try await session.run("SELECT 7")
        server.dropClients()
        try await waitUntilDropped(session)
        _ = try await session.run("SET k v")
        #expect(server.keyspace["k", 7] != nil)
        #expect(server.connectionCount == 2)
        #expect(server.names.count { $0 == "SET" } == 1)
    }

    @Test func `Does not come back after closing`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        await session.close()
        #expect(await session.isAlive == false)
        #expect(await failure { try await session.run("PING") }?.isConnection == true)
        #expect(server.connectionCount == 1)
    }

    @Test func `Closing stops the running command`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("BLPOP", .silence)
        let running = Task { try await session.run("BLPOP q 100") }
        try await server.waitFor("BLPOP")
        await session.close()
        #expect(await failure { try await running.value } == .cancelled)
    }

    @Test(arguments: ["?what\r\n", "$3\r\nabcdef\r\n", ":1\r\n:2\r\n"])
    func `After a protocol error the session is over`(reply: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("GET", reply: reply)
        // The third reply is well formed, but nobody asked for its second half.
        var error: DBError?
        for _ in 0..<2 where error == nil {
            do { _ = try await session.run("GET k") } catch let failure as DBError { error = failure }
        }
        #expect(error?.isProtocolViolation == true)
        #expect(await session.isAlive == false)
        #expect(await failure { try await session.run("PING") }?.isConnection == true)
        #expect(server.connectionCount == 1)
    }

    /// "Pushed data may precede or follow any of RESP's data types but never inside them." The message is the one of the specification.
    @Test func `Push messages are not taken for replies`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let push = ">3\r\n+message\r\n+somechannel\r\n+this is the message\r\n"
        let reply = "$9\r\nGet-Reply\r\n"
        server.on("GET", reply: push + reply)
        #expect(try await session.run("GET k").texts == [["Get-Reply"]])
        server.on("GET", reply: reply + push)
        #expect(try await session.run("GET k").texts == [["Get-Reply"]])
        server.on("GET", .parts((reply + push + push).utf8.map { Data([$0]) }))
        for _ in 0..<3 { #expect(try await session.run("GET k").texts == [["Get-Reply"]]) }
        server.on("GET", nil)
        #expect(try await session.run("PING").texts == [["PONG"]])
    }

    // MARK: Transactions

    @Test func `Runs transactions and shows each result`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let results = try await session.execute("MULTI\nSET a 1\nGET a\nHGETALL a\nEXEC", options: ExecuteOptions())
        #expect(results.map(\.commandTag) == ["OK", "QUEUED", "QUEUED", "QUEUED", nil])
        #expect(results.last?.texts == [["OK"], ["1"], ["(error) WRONGTYPE Operation against a key holding the wrong kind of value"]])
        try await session.useDatabase("1")
        #expect(await session.currentDatabase == "1", "the transaction is over")
    }

    @Test func `The key browser does not get into an open transaction`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        _ = try await session.run("MULTI")
        server.clearLog()
        #expect(await failure { try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) }?.isUnsupported == true)
        #expect(await failure { try await session.mutate(.delete(keys: [bytes("a")])) }?.isUnsupported == true)
        #expect(await failure { try await session.useDatabase("1") }?.isUnsupported == true)
        #expect(await failure { try await session.run("SELECT 1") }?.isUnsupported == true)
        try await session.ping()
        #expect(server.log.isEmpty)
        _ = try await session.run("DISCARD")
        _ = try await session.scanKeys(pattern: nil, cursor: nil, limit: 10)
    }

    @Test func `Explains a transaction that a watched key stopped`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        _ = try await session.execute("WATCH k\nMULTI\nSET k mine", options: ExecuteOptions())
        server.keyspace.put("k", .string(bytes("theirs")))
        let result = try await session.run("EXEC")
        #expect(result.rows == [[.null]])
        #expect(result.notices.count == 1)
        #expect(server.keyspace["k"]?.value == .string(bytes("theirs")))
    }

    @Test(arguments: ["MULTI", "WATCH k"])
    func `A lost connection takes the transaction with it and says so`(command: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        _ = try await session.run(command)
        server.dropClients()
        try await waitUntilDropped(session)
        #expect(await failure { try await session.run("SET k v") }?.isConnection == true)
        #expect(server.keyspace["k"] == nil, "it must not run outside the transaction")
        _ = try await session.run("SET k v")
        #expect(server.keyspace["k"] != nil)
    }

    private func waitUntilDropped(_ session: RedisSession) async throws {
        for _ in 0..<500 {
            if await !session.isAlive { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw FakeFailure("the session did not notice")
    }
}
