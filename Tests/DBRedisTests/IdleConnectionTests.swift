import DBCore
@testable import DBRedis
import Foundation
import Testing

private extension RedisSession {
    /// Asks before every command, and does not wait long for the answer.
    func distrustConnection() { (idleLimit, probeLimit) = (.zero, .milliseconds(300)) }
}

@Suite("Redis: a connection that died while it was idle", .timeLimit(.minutes(1)))
struct IdleConnectionTests {
    private func connect(_ server: FakeRedis, _ purpose: SessionPurpose = .interactive(readOnly: false)) async throws -> RedisSession {
        let session = try await server.connect(purpose, database: "3")
        await session.distrustConnection()
        return session
    }

    @Test func `A command goes through a new connection and never through the dead one`() async throws {
        let server = try await FakeRedis()
        let session = try await connect(server)
        server.on("PING", .silence)
        _ = try await session.run("SET k v")
        #expect(server.connectionCount == 2)
        #expect(server.keyspace["k", 3]?.value == .string(bytes("v")))
        #expect(server.names.count { $0 == "SET" } == 1)
        try await session.mutate(.setString(key: bytes("k"), value: bytes("w")))
        #expect(server.keyspace["k", 3]?.value == .string(bytes("w")))
    }

    @Test func `A working connection stays`() async throws {
        let server = try await FakeRedis()
        let session = try await connect(server)
        for _ in 0..<3 { _ = try await session.run("GET k") }
        #expect(server.connectionCount == 1)
        #expect(server.names.count { $0 == "PING" } == 3)
    }

    /// Any answer will do, also the refusal of a user who may not run it.
    @Test func `A user without PING keeps the connection`() async throws {
        let server = try await FakeRedis(.init(forbidden: ["PING"]))
        let session = try await connect(server)
        _ = try await session.run("GET k")
        #expect(server.connectionCount == 1)
    }

    @Test func `Nobody asks while the connection is in use`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        for _ in 0..<3 { _ = try await session.run("GET k") }
        #expect(!server.names.contains("PING"))
        #expect(await [session.idleLimit, session.probeLimit] == [.seconds(30), .seconds(5)])
    }

    @Test func `The question does not enter the transaction of the user`() async throws {
        let server = try await FakeRedis()
        let session = try await connect(server)
        #expect(try await session.execute("MULTI\nSET k v\nEXEC", options: ExecuteOptions()).last?.texts == [["OK"]])
    }

    @Test func `What was watched is lost with the connection, and the user is told`() async throws {
        let server = try await FakeRedis()
        let session = try await connect(server)
        _ = try await session.run("WATCH k")
        server.on("PING", .silence)
        #expect(await failure { try await session.run("SET k v") }?.message.contains("transaction") == true)
        #expect(server.keyspace["k", 3] == nil)
    }

    @Test func `Cancelling during the question sends nothing`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        await session.setLongProbe()
        server.on("PING", .silence)
        let running = Task { try await session.run("SET k v") }
        try await server.waitFor("PING")
        running.cancel()
        #expect(await failure { try await running.value } == .cancelled)
        #expect(!server.names.contains("SET"))
    }
}

private extension RedisSession {
    func setLongProbe() { (idleLimit, probeLimit) = (.zero, .seconds(30)) }
}
