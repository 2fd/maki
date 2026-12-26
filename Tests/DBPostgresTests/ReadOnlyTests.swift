import DBCore
import DBPostgres
import Foundation
import Testing

/// RO-3, RO-4
@Suite struct ReadOnlyTests {
    static let purposes: [SessionPurpose] = [.agent(readOnly: true), .interactive(readOnly: true)]
    private static let setup = "SHOW transaction_read_only"

    @Test(arguments: purposes) func wrapsEachStatementInATransactionThatIsRolledBack(purpose: SessionPurpose) async throws {
        let server = try await FakePostgres { _ in .rows([FakeColumn("n", OID.int4)], [["1"]]) }
        let session = try await server.connect(purpose)
        let marker = server.statements.count
        let result = try await session.execute("SELECT n FROM t;", options: .init(timeout: .seconds(30))).first
        #expect(result?.rows == [[.int(1)]])
        #expect(server.statements(after: marker) == [
            "BEGIN TRANSACTION READ ONLY", "SET LOCAL statement_timeout = 32000", "SET LOCAL standard_conforming_strings = on",
            "SHOW transaction_read_only", "SHOW standard_conforming_strings", "P:SELECT n FROM t", "ROLLBACK",
        ])
    }

    /// PostgreSQL does not start parallel workers for an Execute message with a row count. CockroachDB has no such rule, and older
    /// versions cannot cancel.
    @Test(arguments: [(nil, 0), ("CockroachDB CCL v23.1.11 (x86_64-pc-linux-gnu, built 2023/09/27 01:53:43, go1.19.10)", 101)] as [(String?, Int)])
    func asksPostgresForEveryRow(banner: String?, expected: Int) async throws {
        var settings = FakePostgres.Settings()
        if let banner { settings.banner = banner }
        let server = try await FakePostgres(settings) { _ in .rows([FakeColumn("count", OID.int8)], [["7"]]) }
        for purpose in Self.purposes {
            _ = try await server.connect(purpose).execute("SELECT count(*) FROM events", options: .init(rowLimit: 100))
        }
        let execute = Bytes.message("E", Bytes().string("").int32(expected))
        #expect(server.record.current.received.map { $0.range(of: execute) != nil } == [true, true])
    }

    /// TX-1: what an agent that can write sends.
    @Test func aTransactionThatWrites() async throws {
        let server = try await FakePostgres { $0.hasPrefix("BAD") ? .error(code: "42601", message: "syntax error") : .command("UPDATE 2") }
        let atomic = ExecuteOptions(isAtomic: true), session = try await server.connect(.agent(readOnly: false))
        var marker = server.statements.count
        #expect(try await session.execute("UPDATE a SET b = 1; UPDATE c SET d = 1", options: atomic).map(\.affectedRows) == [2, 2])
        #expect(server.statements(after: marker) == ["BEGIN", "UPDATE a SET b = 1", "UPDATE c SET d = 1", "COMMIT"])
        marker = server.statements.count
        #expect(await dbError { try await session.execute("UPDATE a SET b = 1; BAD", options: atomic) }?.serverError?.code == "42601")
        #expect(server.statements(after: marker) == ["BEGIN", "UPDATE a SET b = 1", "BAD", "ROLLBACK"])
        // The policy refuses this one before. If it did not, the server still says that the transaction is over.
        guard case .outcomeUnknown = await dbError({ try await session.execute("UPDATE a SET b = 1; CALL commits(); UPDATE c SET d = 1", options: atomic) }) else { Issue.record("nobody noticed"); return }
        #expect(server.statements.last == "CALL commits()")
        #expect(try await session.execute("UPDATE a SET b = 1", options: .init()).count == 1)
    }

    /// Before the session is handed over.
    @Test func refusesAServerThatDoesNotEnforceIt() async throws {
        var settings = FakePostgres.Settings()
        settings.enforcesReadOnly = false
        let server = try await FakePostgres(settings)
        #expect(await dbError { try await server.connect(.agent(readOnly: true)) }?.isUnsupported == true)
        #expect(await dbError { try await server.connect(.interactive(readOnly: true)) }?.isUnsupported == true)
        #expect(await (try server.connect(.agent(readOnly: false))).isAlive)
    }

    @Test func refusesAServerThatReadsStringsDifferently() async throws {
        var settings = FakePostgres.Settings()
        settings.parameters["standard_conforming_strings"] = "off"
        let server = try await FakePostgres(settings)
        #expect(await dbError { try await server.connect(.agent(readOnly: true)) }?.isUnsupported == true)
    }

    @Test(arguments: purposes) func passesOnTheRefusalOfTheServer(purpose: SessionPurpose) async throws {
        let server = try await FakePostgres { _ in .command("DELETE 5") }
        let session = try await server.connect(purpose)
        let error = await dbError { try await session.execute("DELETE FROM t", options: .init()) }?.serverError
        #expect(error?.code == "25006")
        #expect(server.statements.last == "ROLLBACK")
        #expect(await session.isAlive)
    }

    @Test func refusesSeveralStatementsWithoutSendingThem() async throws {
        let server = try await FakePostgres()
        let session = try await server.connect(.agent(readOnly: true))
        let marker = server.statements.count
        #expect(await dbError { try await session.execute("SELECT 1; SELECT 2", options: .init()) }?.isUnsupported == true)
        #expect(server.statements(after: marker).isEmpty)
    }

    /// A text that this app reads as one statement and the server as two: the extended protocol refuses it.
    @Test func theServerRefusesWhatTheLexerMisses() async throws {
        let server = try await FakePostgres { _ in .command("DELETE 1") }
        let session = try await server.connect(.agent(readOnly: true))
        let error = await dbError { try await session.execute("SELECT 'a; DELETE FROM t", options: .init()) }?.serverError
        #expect(error?.code == "42601")
        #expect(server.statements.last == "ROLLBACK")
    }

    @Test func pointsAtErrors() async throws {
        let server = try await FakePostgres { _ in .error(code: "42703", message: "column \"x\" does not exist", extra: ["P": "13"]) }
        let session = try await server.connect(.agent(readOnly: true))
        #expect(await dbError { try await session.execute("SELECT '👍', x", options: .init()) }?.serverError?.position == 13)
    }

    /// RW-only operations, and the filter of the user, which could call a function.
    @Test func protectsBrowsingAndRefusesEdits() async throws {
        let server = try await FakePostgres { _ in .rows([FakeColumn("n", OID.int8)], [["1"]]) }
        let session = try await server.connect(.interactive(readOnly: true))
        let table = ObjectRef(schema: "public", name: "t")
        let marker = server.statements.count
        _ = try await session.browse(BrowseRequest(object: table, filter: .raw("drop_all()"), limit: 10))
        // The first one asks the catalog for the key.
        #expect(server.statements(after: marker).dropFirst() == [
            "BEGIN TRANSACTION READ ONLY", "SET LOCAL statement_timeout = 3600000", "SET LOCAL standard_conforming_strings = on",
            "SET LOCAL synchronize_seqscans = off", "SHOW transaction_read_only", "SHOW standard_conforming_strings",
            "P:SELECT * FROM \"public\".\"t\" WHERE (drop_all()) LIMIT 10", "ROLLBACK",
        ])

        let changes = ChangeSet(object: table, columns: [ColumnInfo(name: "n", typeName: "bigint", kind: .integer)], changes: [.insert(values: ["n": .int(1)])])
        #expect(await dbError { try await session.apply(changes) }?.isUnsupported == true)
        #expect(!server.statements.contains { $0.contains("INSERT") })
    }

    /// The connection is not reused if it cannot leave the transaction.
    @Test func closesAConnectionThatDoesNotRollBack() async throws {
        let server = try await FakePostgres { _ in .hangUp }
        let session = try await server.connect(.agent(readOnly: true))
        #expect(await dbError { try await session.execute("SELECT 1", options: .init()) }?.isOutcomeUnknown == true)
        #expect(await !session.isAlive)
        #expect(await dbError { try await session.execute("SELECT 1", options: .init()) }?.isConnection == true)
        #expect(server.record.current.startups.count == 1)
    }
}
