import DBCore
import Foundation
import Testing
@testable import DBMySQL

private let drop = FakeReply.custom { peer in peer.close(); throw TestFailure("dropped") }

private func disconnection(of session: MySQLSession) async throws {
    while await session.isAlive { try await Task.sleep(for: .milliseconds(2)) }
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionLossTests {
    @Test func lostAfterSendingHasNoKnownOutcome() async throws {
        let server = try await FakeServer { sql, _ in sql == "INSERT INTO t VALUES (1)" ? drop : nil }
        let session = try await connect(server)
        guard case .outcomeUnknown = await failure({ try await session.execute("INSERT INTO t VALUES (1)", options: ExecuteOptions()) }) else {
            Issue.record("the statement may have run")
            return
        }
        #expect(await !session.isAlive)
        #expect(server.userStatements == ["INSERT INTO t VALUES (1)"], "never sent again")
    }

    @Test func reconnectsBeforeSending() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        _ = try await session.execute("USE `archive`", options: ExecuteOptions())
        server.connections[0].close()
        try await disconnection(of: session)
        let result = try #require(try await session.execute("DELETE FROM t", options: ExecuteOptions()).first)
        #expect(result.notices.contains { $0.contains("Connected again") })
        #expect(server.connections.count == 2)
        #expect(server.connections[1].login.withLock { $0?.database } == "archive")
        #expect(server.userStatements.filter { $0 == "DELETE FROM t" }.count == 1)
        #expect(await session.isAlive)
    }

    /// Going on after a reconnection would run the rest of the transaction outside of it.
    @Test func openTransactionIsReported() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        _ = try await session.execute("BEGIN", options: ExecuteOptions())
        server.connections[0].close()
        try await disconnection(of: session)
        guard case .connection(let message) = await failure({ try await session.execute("DELETE FROM t", options: ExecuteOptions()) }) else {
            Issue.record("the transaction was lost in silence")
            return
        }
        #expect(message.contains("transaction"))
        #expect(!server.userStatements.contains("DELETE FROM t"))
        _ = try await session.execute("DELETE FROM t", options: ExecuteOptions())
    }

    /// The transaction of a read-only session belongs to the driver, so there is nothing to report.
    @Test func readOnlySessionsReconnectInSilence() async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT 1" ? drop : nil }
        let session = try await connect(server, .interactive(readOnly: true))
        guard case .outcomeUnknown = await failure({ try await session.execute("SELECT 1", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        #expect(try await session.execute("SELECT 2", options: ExecuteOptions()).count == 1)
        #expect(server.statements.filter { $0 == "SET SESSION TRANSACTION READ ONLY" }.count == 2, "the new connection is read-only too")
    }

    @Test func scriptStopsWhenTheConnectionDrops() async throws {
        let server = try await FakeServer { sql, _ in
            guard sql == "SET @a = 1" else { return nil }
            return .custom { peer in
                try await peer.answer(.ok())
                peer.close()
                throw TestFailure("dropped")
            }
        }
        let session = try await connect(server)
        guard case .connection = await failure({ try await session.execute("SET @a = 1; DELETE FROM t WHERE a = @a", options: ExecuteOptions()) }) else {
            Issue.record("no error")
            return
        }
        #expect(server.connections.count == 1)
    }

    @Test func agentSessionsNeverReconnect() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, .agent(readOnly: false))
        server.connections[0].close()
        try await disconnection(of: session)
        guard case .connection = await failure({ try await session.execute("SELECT 1", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        guard case .connection = await failure({ try await session.ping() }) else { Issue.record("no error"); return }
        #expect(server.connections.count == 1)
    }

    /// MySQL 8.0.24 explains an idle timeout with an error that carries the sequence number 0.
    @Test func goodbyeOfTheServerIsShown() async throws {
        let message = "The client was disconnected by the server because of inactivity."
        let server = try await FakeServer { sql, _ in
            sql == "SELECT 1" ? .custom { peer in try await peer.send(FakeWire.error(4031, message), sequence: 0); throw TestFailure("gone") } : nil
        }
        let session = try await connect(server)
        guard case .outcomeUnknown(let text) = await failure({ try await session.execute("SELECT 1", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        #expect(text.contains(message))
        #expect(await !session.isAlive)
    }

    @Test func catalogQueriesFailAsConnectionErrors() async throws {
        let server = try await FakeServer { sql, _ in sql == "SHOW DATABASES" ? drop : nil }
        let session = try await connect(server)
        guard case .connection = await failure({ try await session.listDatabases() }) else { Issue.record("no error"); return }
    }

    @Test func closeIsFinal() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        await session.close()
        await session.close()
        #expect(await !session.isAlive)
        #expect(await failure { try await session.execute("SELECT 1", options: ExecuteOptions()) } == .connection("The session is closed."))
        #expect(server.connections.count == 1)
    }
}

/// The database in use disappears while the connection is down.
@Suite(.timeLimit(.minutes(1))) struct DatabaseLossTests {
    /// Only the first connection can start in the database.
    private func fake(refusing code: UInt16, _ message: String) async throws -> FakeServer {
        try await FakeServer(.init(databaseError: { database, connection in database != nil && connection > 1 ? (code, message) : nil })) { sql, _ in
            sql == "SHOW DATABASES" ? .rows([FakeColumn(name: "Database")], [["other"]]) : nil
        }
    }

    private func droppedSession(of server: FakeServer, _ purpose: SessionPurpose = .interactive(readOnly: false)) async throws -> MySQLSession {
        let session = try await connect(server, purpose)
        #expect(await session.currentDatabase == "shop")
        server.connections[0].close()
        try await disconnection(of: session)
        return session
    }

    @Test(arguments: [(UInt16(1049), "Unknown database 'shop'"), (1044, "Access denied for user 'root'@'%' to database 'shop'")])
    func connectsWithoutIt(code: UInt16, message: String) async throws {
        let server = try await fake(refusing: code, message)
        let session = try await droppedSession(of: server)
        let notices = try #require(try await session.execute("SELECT 1", options: ExecuteOptions()).first?.notices)
        #expect(notices.contains { $0.contains("“shop”") && $0.contains(message) })
        #expect(await session.currentDatabase == nil)
        #expect(server.connections.map { $0.login.withLock { $0?.database } } == ["shop", "shop", nil])
    }

    @Test func leavesItForAnotherOne() async throws {
        let server = try await fake(refusing: 1049, "Unknown database 'shop'")
        let session = try await droppedSession(of: server)
        try await session.useDatabase("other")
        #expect(await session.currentDatabase == "other")
    }

    @Test func listsTheOtherOnes() async throws {
        let server = try await fake(refusing: 1049, "Unknown database 'shop'")
        #expect(try await droppedSession(of: server).listDatabases() == ["other"])
    }

    /// Trying again without the database would only count as another failed login.
    @Test func wrongPasswordIsNotTriedTwice() async throws {
        let server = try await fake(refusing: 1045, "Access denied for user 'root'@'localhost' (using password: YES)")
        let session = try await droppedSession(of: server)
        guard case .authentication = await failure({ try await session.execute("SELECT 1", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        #expect(server.connections.count == 2)
    }

    /// Whatever a proxy means by it.
    @Test func refusalWithoutADatabase() async throws {
        let server = try await FakeServer(.init(databaseError: { _, connection in connection > 1 ? (1049, "Unknown database") : nil }))
        let session = try await droppedSession(of: server)
        #expect(await failure { try await session.execute("SELECT 1", options: ExecuteOptions()) } == .server(ServerError(message: "Unknown database", code: "1049")))
    }

    @Test func firstConnectionNeedsIt() async throws {
        let server = try await FakeServer(.init(databaseError: { _, _ in (1044, "Access denied to database 'shop'") }))
        #expect(await failure { try await connect(server) } == .authentication("Access denied to database 'shop'"))
        #expect(server.connections.count == 1)
    }
}

/// Connections that died without a sign of it: the Mac slept, the VPN changed or a firewall forgot them.
@Suite(.timeLimit(.minutes(1))) struct StaleConnectionTests {
    private static func tuning(idleLimit: Duration) -> MySQLSession.Tuning {
        var tuning = MySQLSession.Tuning.fast
        (tuning.idleLimit, tuning.probeLimit) = (idleLimit, .seconds(1))
        return tuning
    }

    @Test func reconnectsBeforeSending() async throws {
        let server = try await FakeServer { sql, _ in sql.hasPrefix("DELETE") ? .ok(affected: 1) : nil }
        let session = try await connect(server, tuning: Self.tuning(idleLimit: .zero))
        server.connections[0].goStale()
        let result = try #require(try await session.execute("DELETE FROM t", options: ExecuteOptions()).first)
        #expect(result.affectedRows == 1)
        #expect(result.notices.contains { $0.contains("Connected again") })
        #expect(server.connections.count == 2)
        #expect(server.userStatements == ["DELETE FROM t"], "never sent through the dead connection")

        server.connections[1].goStale()
        try await session.apply(ChangeSet(object: ObjectRef(name: "t"), columns: [ColumnInfo(name: "id", typeName: "int", kind: .integer)], changes: [.delete(identity: ["id": .int(1)])]))
        #expect(server.connections.count == 3)
    }

    @Test func lostTransactionIsReported() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, tuning: Self.tuning(idleLimit: .zero))
        _ = try await session.execute("BEGIN", options: ExecuteOptions())
        server.connections[0].goStale()
        guard case .connection(let message) = await failure({ try await session.execute("DELETE FROM t", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        #expect(message.contains("transaction"))
        #expect(!server.userStatements.contains("DELETE FROM t"))
    }

    @Test func agentSessionsFailAtOnce() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, .agent(readOnly: false), tuning: Self.tuning(idleLimit: .zero))
        server.connections[0].goStale()
        guard case .connection = await failure({ try await session.execute("DELETE FROM t", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        #expect(server.userStatements.isEmpty)
        #expect(server.connections.count == 1)
    }

    @Test func workingConnectionsStay() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, tuning: Self.tuning(idleLimit: .zero))
        _ = try await session.execute("BEGIN", options: ExecuteOptions())
        _ = try await session.execute("DELETE FROM t", options: ExecuteOptions())
        #expect(server.connections.count == 1)
        #expect(server.connections[0].pings == 2)
        #expect(server.connections[0].status & 1 == 1, "the transaction goes on")
    }

    @Test func noProbeWhileInUse() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, tuning: Self.tuning(idleLimit: .seconds(30)))
        for _ in 0..<3 { _ = try await session.execute("SELECT 1", options: ExecuteOptions()) }
        #expect(server.connections[0].pings == 0)
        #expect(MySQLSession.Tuning().idleLimit == .seconds(30))
        #expect(MySQLSession.Tuning().probeLimit == .seconds(5))
    }

    /// The probe is not a reason to go on after the user gave up.
    @Test func cancelDuringTheProbe() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, tuning: Self.tuning(idleLimit: .zero))
        server.connections[0].goStale()
        let task = Task { try await session.execute("DELETE FROM t", options: ExecuteOptions()) }
        while server.connections[0].pings == 0 { try await Task.sleep(for: .milliseconds(2)) }
        await session.cancel()
        #expect(await failure { try await task.value } == .cancelled)
        #expect(server.connections.count == 1)
        #expect(server.userStatements.isEmpty)
    }
}

/// What a broken or hostile server can send. The client must fail with an error, close and never hang or crash.
@Suite(.timeLimit(.minutes(1))) struct HostileServerTests {
    private func outcome(of packets: [[UInt8]], sequence: UInt8 = 1) async throws -> (error: DBError?, isAlive: Bool) {
        let server = try await FakeServer { sql, _ in
            sql == "SELECT 1" ? .custom { peer in try await peer.send(packets, sequence: sequence); try await Task.sleep(for: .seconds(30)) } : nil
        }
        let session = try await connect(server, .agent(readOnly: false))
        return (await failure { try await session.execute("SELECT 1", options: ExecuteOptions(timeout: .seconds(5))) }, await session.isAlive)
    }

    private static let column = FakeColumn(name: "c")

    private static let broken: [(name: String, packets: [[UInt8]], sequence: UInt8)] = [
        ("out of order", [FakeWire.ok()], 3),
        ("empty packet", [[]], 1),
        ("cut OK packet", [[0x00, 0x00]], 1),
        ("too many columns", [[0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]], 1),
        ("cut column", [[0x01], [0x03, 0x64]], 1),
        ("huge length in a column", [[0x01], [0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0x64]], 1),
        ("row that is too short", [[0x02], column.payload, column.payload, [0x01, 0x61]], 1),
        ("row that is too long", [[0x01], column.payload, [0x01, 0x61, 0x01, 0x62]], 1),
        ("empty row", [[0x01], column.payload, []], 1),
        ("value past the end", [[0x01], column.payload, [0xFC, 0xFF, 0xFF, 0x61]], 1),
        ("local file", [[0xFB] + Array("/etc/passwd".utf8)], 1),
    ]

    @Test(arguments: broken.indices) func brokenAnswers(index: Int) async throws {
        let example = Self.broken[index]
        let (error, isAlive) = try await outcome(of: example.packets, sequence: example.sequence)
        guard case .protocolViolation = error else { Issue.record("\(example.name): got \(String(describing: error))"); return }
        #expect(!isAlive, "\(example.name)")
    }

    /// Nothing but the login and the refusal goes to a server that asks for a file (Reference, `page_protocol_com_query_response_local_infile_request`).
    @Test func neverSendsLocalFiles() async throws {
        let server = try await FakeServer { sql, _ in
            guard sql.hasPrefix("LOAD DATA") else { return nil }
            return .custom { peer in
                try await peer.write([UInt8](hex("0c 00 00 01 fb 2f 65 74 63 2f 70 61 73 73 77 64")))
                let sent = try await peer.receive()
                Issue.record("the client sent \(sent.count) bytes")
            }
        }
        let session = try await connect(server)
        #expect(server.connections[0].login.withLock { $0!.capabilities } & 1 << 7 == 0)
        guard case .protocolViolation = await failure({ try await session.execute("LOAD DATA LOCAL INFILE '/etc/passwd' INTO TABLE t", options: ExecuteOptions()) }) else {
            Issue.record("no error")
            return
        }
        #expect(await !session.isAlive)
    }

    /// Valid conversations with random changes. Whatever happens, the call ends.
    @Test func randomDamage() async throws {
        let good = [[0x02], FakeColumn(name: "a").payload, FakeColumn(name: "b", type: 246).payload, FakeWire.row(["abc", nil]), FakeWire.row([nil, "1.5"]),
                    FakeWire.ok(header: 0xFE)].enumerated().flatMap { FakeConnection.frame($1, sequence: UInt8($0 + 1)) }
        var generator = SplitMix(state: 20_261_221)
        for _ in 0..<150 {
            var bytes = good
            for _ in 0..<Int.random(in: 1...3, using: &generator) {
                switch Int.random(in: 0..<3, using: &generator) {
                case 0: bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                case 1: bytes.removeSubrange(Int.random(in: 0..<bytes.count, using: &generator)...)
                default: bytes.insert(UInt8.random(in: 0...255, using: &generator), at: Int.random(in: 0...bytes.count, using: &generator))
                }
                if bytes.isEmpty { bytes = [0] }
            }
            let damaged = bytes
            let server = try await FakeServer { sql, _ in
                sql == "SELECT 1" ? .custom { peer in try await peer.write(damaged); throw TestFailure("done") } : nil
            }
            let session = try await connect(server, .agent(readOnly: false))
            _ = await failure { try await session.execute("SELECT 1", options: ExecuteOptions(timeout: .seconds(5))) }
        }
    }

    @Test func randomGreetings() async throws {
        let good = FakeWire.greeting(version: "8.4.5", connectionID: 7, nonce: Array(repeating: 65, count: 20), capabilities: FakeServer.allCapabilities, plugin: "caching_sha2_password")
        var generator = SplitMix(state: 7)
        for _ in 0..<20_000 {
            var bytes = good
            for _ in 0..<Int.random(in: 1...4, using: &generator) { bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            bytes = Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &generator)))
            _ = try? Greeting(Data(bytes))
            _ = try? ColumnDefinition(Data(bytes))
            _ = try? ErrorPacket(Data(bytes))
            _ = try? CompletionPacket(ok: Data(bytes))
            _ = try? CompletionPacket(endOfRows: Data(bytes), capabilities: .deprecateEOF)
        }
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ value >> 30) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ value >> 27) &* 0x94D0_49BB_1331_11EB
        return value ^ value >> 31
    }
}
