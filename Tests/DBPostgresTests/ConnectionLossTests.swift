@testable import DBPostgres
import DBCore
import Foundation
import Testing

/// ENG-4
@Suite struct ConnectionLossTests {
    private static let one = Reply.rows([FakeColumn("n", OID.int4)], [["1"]])

    private func waitUntilDropped(_ session: PostgresSession) async throws {
        for _ in 0..<400 {
            if await !session.isAlive { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure("the session did not notice")
    }

    @Test func saysWhenItDoesNotKnowIfTheStatementRan() async throws {
        let server = try await FakePostgres { $0.contains("fragile") ? .hangUp : Self.one }
        let session = try await server.connect()
        #expect(await dbError { try await session.execute("UPDATE fragile SET n = 1", options: .init()) }?.isOutcomeUnknown == true)
        #expect(server.statements.filter { $0.contains("fragile") }.count == 1)
        #expect(await !session.isAlive)
    }

    @Test func reconnectsBeforeTheNextStatement() async throws {
        let server = try await FakePostgres { _ in Self.one }
        let session = try await server.connect()
        server.dropConnections()
        try await waitUntilDropped(session)
        let result = try await session.execute("SELECT 1", options: .init()).first
        #expect(result?.rows == [[.int(1)]])
        #expect(result?.notices.first?.contains("opened again") == true)
        #expect(server.record.current.startups.count == 2)
        #expect(try await session.execute("SELECT 1", options: .init()).first?.notices == [])
    }

    /// The rest of the transaction would otherwise run on its own.
    @Test func doesNotReconnectOverALostTransaction() async throws {
        let server = try await FakePostgres { _ in .command("UPDATE 1") }
        let session = try await server.connect()
        _ = try await session.execute("BEGIN; UPDATE t SET n = 1", options: .init())
        server.dropConnections()
        try await waitUntilDropped(session)
        let marker = server.statements.count
        #expect(await dbError { try await session.execute("UPDATE t SET n = 2; COMMIT", options: .init()) }?.isConnection == true)
        #expect(server.statements(after: marker).isEmpty)
        #expect(try await session.execute("UPDATE t SET n = 3", options: .init()).first?.affectedRows == 1)
    }

    /// Nothing told this Mac that the other side is gone, as after it slept.
    @Test func noticesASilentConnectionBeforeUsingIt() async throws {
        let server = try await FakePostgres { _ in Self.one }
        let session = try await server.connect()
        await session.treatAsIdle()
        #expect(try await session.execute("SELECT 1", options: .init()).first?.notices == [])
        server.record.update { $0.isSilent = true }
        let result = try await session.execute("SELECT 2", options: .init()).first
        #expect(result?.rows == [[.int(1)]])
        #expect(result?.notices.first?.contains("opened again") == true)
        #expect(server.statements.filter { $0 == "SELECT 2" }.count == 1)
        #expect(server.record.current.startups.count == 2)
    }

    @Test func agentsDoNotReconnect() async throws {
        let server = try await FakePostgres { _ in Self.one }
        let session = try await server.connect(.agent(readOnly: false))
        server.dropConnections()
        try await waitUntilDropped(session)
        #expect(await dbError { try await session.execute("SELECT 1", options: .init()) }?.isConnection == true)
        #expect(server.record.current.startups.count == 1)
    }

    @Test func pingReportsAndDoesNotReconnect() async throws {
        let server = try await FakePostgres()
        let session = try await server.connect()
        try await session.ping()
        server.dropConnections()
        try await waitUntilDropped(session)
        #expect(await dbError { try await session.ping() }?.isConnection == true)
        #expect(server.record.current.startups.count == 1)
    }

    /// The server said what happened before it hung up.
    @Test func reportsAFatalError() async throws {
        let server = try await FakePostgres { _ in .fatal(code: "57P01", message: "terminating connection due to administrator command") }
        let session = try await server.connect()
        #expect(await dbError { try await session.execute("SELECT 1", options: .init()) }?.serverError?.code == "57P01")
        #expect(await !session.isAlive)
    }

    @Test(arguments: [
        Data(hex: "7e 00 00 00 04"),                                               // Unknown type.
        Data(hex: "44 00 00 00 0b 00 01 00 00 00 01 31"),                          // A row without its description.
        Data(hex: "43 ff ff ff ff"),                                               // Negative length.
        Data(hex: "5a 00 00 00 05 49"),                                            // Ready, without an answer.
        Data(hex: "52 00 00 00 08 00 00 00 03"),                                   // Asks for the password again.
    ]) func closesAfterAProtocolError(bytes: Data) async throws {
        let server = try await FakePostgres { $0.contains("evil") ? .raw(bytes) : Self.one }
        for purpose in [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)] {
            let session = try await server.connect(purpose)
            #expect(await dbError { try await session.execute("SELECT evil", options: .init()) }?.isProtocolViolation == true)
            #expect(await !session.isAlive)
            #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
        }
    }

    @Test func changesDatabaseByReconnecting() async throws {
        let server = try await FakePostgres { _ in .command("OK") }
        let session = try await server.connect()
        try await session.useDatabase("sales")
        #expect(await session.currentDatabase == "sales")
        #expect(server.record.current.startups.map { $0["database"] } == ["app", "sales"])
        try await server.eventually("the first connection says goodbye") { $0.terminations == 1 }
        try await session.useDatabase("sales")
        #expect(server.record.current.startups.count == 2)

        _ = try await session.execute("BEGIN", options: .init())
        #expect(await dbError { try await session.useDatabase("app") }?.isUnsupported == true)
        #expect(await session.currentDatabase == "sales")
    }

    @Test func keepsTheDatabaseWhenTheOtherOneFails() async throws {
        let server = try await FakePostgres(.init(login: .custom { backend in
            guard backend.database == "app" else {
                try await backend.sendError(code: "3D000", message: "database does not exist", severity: "FATAL")
                throw TestFailure("done")
            }
        })) { _ in Self.one }
        let session = try await server.connect()
        #expect(await dbError { try await session.useDatabase("nope") }?.serverError?.code == "3D000")
        #expect(await session.currentDatabase == "app")
        #expect(try await session.execute("SELECT 1", options: .init()).count == 1)
    }

    @Test func restoresTheEncodingThatItNeeds() async throws {
        let changed = Bytes.message("S", Bytes().string("client_encoding").string("LATIN1")) + Bytes.message("C", Bytes().string("SET"))
        let server = try await FakePostgres { $0 == "change encoding" ? .raw(changed) : Self.one }
        let session = try await server.connect()
        _ = try await session.execute("change encoding", options: .init())
        _ = try await session.execute("SELECT 'ñ'", options: .init())
        #expect(server.statements.suffix(2) == ["SET client_encoding TO 'UTF8'", "SELECT 'ñ'"])
    }

    /// As in an old dump. The server would store the UTF-8 bytes of the text as if they were LATIN1.
    @Test func setsTheEncodingAgainBetweenTheStatementsOfOneText() async throws {
        let server = try await FakePostgres { _ in .command("INSERT 0 1") }
        let session = try await server.connect(.agent(readOnly: false))
        let marker = server.statements.count
        _ = try await session.execute("SET client_encoding = 'LATIN1'; INSERT INTO t VALUES ('é'); INSERT INTO t VALUES ('ñ')", options: .init())
        #expect(server.statements(after: marker) == ["SET client_encoding = 'LATIN1'", "SET client_encoding TO 'UTF8'", "INSERT INTO t VALUES ('é')",
                                                     "INSERT INTO t VALUES ('ñ')"])
    }
}

private extension PostgresSession {
    func treatAsIdle() { idleLimit = .zero }
}
