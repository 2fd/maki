import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

private let text = FakeColumn(name: "name")

@Suite(.timeLimit(.minutes(1))) struct ReadOnlyTests {
    private static let transaction = ["START TRANSACTION READ ONLY", "ROLLBACK"]

    @Test(arguments: [SessionPurpose.agent(readOnly: true), .interactive(readOnly: true)]) func everyStatementIsWrapped(purpose: SessionPurpose) async throws {
        let server = try await FakeServer { sql, _ in sql.hasPrefix("SELECT name") ? .rows([text], [["a"]]) : nil }
        let session = try await connect(server, purpose)
        #expect(server.statements.contains("SET SESSION sql_mode = 'STRICT_TRANS_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION,ONLY_FULL_GROUP_BY'"))
        #expect(server.statements.contains("SET SESSION TRANSACTION READ ONLY"))
        #expect(try await session.execute("SELECT name FROM t;", options: ExecuteOptions()).first?.rows == [[.text("a")]])
        #expect(server.userStatements == ["START TRANSACTION READ ONLY", "SELECT name FROM t", "ROLLBACK"])
        #expect(server.connections[0].status & 1 == 0, "no transaction stays open")
    }

    @Test func rollsBackAfterFailures() async throws {
        let refusal = "Cannot execute statement in a READ ONLY transaction."
        let server = try await FakeServer { sql, _ in sql.hasPrefix("WITH") ? .error(1792, refusal, state: "25006") : nil }
        let session = try await connect(server, .agent(readOnly: true))
        let sql = "WITH a AS (SELECT 1) DELETE FROM t"
        #expect(await failure { try await session.execute(sql, options: ExecuteOptions()) } == .server(ServerError(message: refusal, code: "1792")))
        #expect(server.userStatements == ["START TRANSACTION READ ONLY", sql, "ROLLBACK"])
    }

    /// A server that takes the words and then allows writes, as TiDB documents, or that rejects them.
    @Test func refusesServersThatDoNotEnforceIt() async throws {
        let lenient = try await FakeServer(.init(confirmsReadOnly: false))
        let session = try await connect(lenient, .agent(readOnly: true))
        guard case .unsupported = await failure({ try await session.execute("SELECT 1", options: ExecuteOptions()) }) else { Issue.record("it ran"); return }
        #expect(lenient.userStatements == Self.transaction)

        let rejecting = try await FakeServer { sql, _ in sql == "START TRANSACTION READ ONLY" ? .error(1235, "This version doesn't yet support 'READ ONLY'") : nil }
        let other = try await connect(rejecting, .agent(readOnly: true))
        guard case .unsupported = await failure({ try await other.execute("SELECT 1", options: ExecuteOptions()) }) else { Issue.record("it ran"); return }
        #expect(!rejecting.userStatements.contains("SELECT 1"))

        let without = try await FakeServer { sql, _ in sql == "SET SESSION TRANSACTION READ ONLY" ? .error(1064, "syntax error") : nil }
        guard case .unsupported = await failure({ try await connect(without, .agent(readOnly: true)) }) else { Issue.record("it connected"); return }
    }

    /// TX-1: what an agent that can write sends.
    @Test func aTransactionThatWrites() async throws {
        let server = try await FakeServer { sql, peer in
            if sql.hasPrefix("ALTER") { return .ok(status: 2) }
            return sql.hasPrefix("BAD") ? .error(1064, "syntax error") : sql.hasPrefix("UPDATE") ? .ok(affected: 2, status: 3) : nil
        }
        let atomic = ExecuteOptions(isAtomic: true), session = try await connect(server, .agent(readOnly: false))
        #expect(try await session.execute("UPDATE a SET b = 1; UPDATE c SET d = 1", options: atomic).map(\.affectedRows) == [2, 2])
        #expect(server.userStatements == ["START TRANSACTION", "UPDATE a SET b = 1", "UPDATE c SET d = 1", "COMMIT"])
        guard case .server = await failure({ try await session.execute("UPDATE a SET b = 1; BAD", options: atomic) }) else { Issue.record("it ran"); return }
        #expect(server.userStatements.suffix(4) == ["START TRANSACTION", "UPDATE a SET b = 1", "BAD", "ROLLBACK"])
        // The server saved it at once, and only its flags say so.
        guard case .outcomeUnknown = await failure({ try await session.execute("ALTER TABLE a ADD b int; UPDATE a SET b = 1", options: atomic) }) else { Issue.record("nobody noticed"); return }
        #expect(server.userStatements.last == "ROLLBACK" && !server.userStatements.suffix(2).contains("UPDATE a SET b = 1"))
    }

    /// Only what the server confirmed counts (D14).
    @Test func saysWhoEnforcesIt() async throws {
        #expect(await (try connect(FakeServer(), .agent(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try connect(FakeServer(), .interactive(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try connect(FakeServer())).readOnlyGuarantee == .unchecked)
        #expect(await !(try connect(FakeServer(.init(confirmsReadOnly: false)), .agent(readOnly: true))).readOnlyGuarantee.isByServer)
        let rejecting = try await FakeServer { sql, _ in sql == "START TRANSACTION READ ONLY" ? .error(1235, "not yet") : nil }
        #expect(await !(try connect(rejecting, .agent(readOnly: true))).readOnlyGuarantee.isByServer)
    }

    /// `vtgate` answers with only the flags of a transaction and of autocommit: `fillInTxStatusFlags` in go/vt/vtgate/plugin_mysql_server.go.
    @Test(arguments: [("8.0.30-Vitess", "MySQL Community Server - GPL"), ("8.0.30", "PlanetScale")])
    func vitessIsExplained(version: String, comment: String) async throws {
        let server = try await FakeServer(.init(version: version, comment: comment, confirmsReadOnly: false)), session = try await connect(server, .agent(readOnly: true))
        let guarantee = await session.readOnlyGuarantee, error = await failure { try await session.execute("SELECT 1", options: ExecuteOptions()) }
        #expect(!guarantee.isByServer && guarantee.reason.contains("PlanetScale for MySQL") && guarantee.reason.contains("nothing can run"))
        guard case .nothingRuns = guarantee else { return #expect(Bool(false), "the form has to tell it from an app that only blocks changes") }
        #expect(error?.localizedDescription.contains("PlanetScale for MySQL") == true && error?.localizedDescription.contains("agents cannot run statements") == true)
        #expect(server.userStatements == Self.transaction)
    }

    /// With `ANSI_QUOTES` the server would read `"` as an identifier and the policy as a string.
    @Test func refusesAModeThatCannotBeChanged() async throws {
        let server = try await FakeServer(.init(sqlMode: "ANSI_QUOTES")) { sql, _ in sql.hasPrefix("SET SESSION sql_mode") ? .ok() : nil }
        guard case .unsupported = await failure({ try await connect(server, .agent(readOnly: true)) }) else { Issue.record("it connected"); return }
    }

    /// The transaction of the server does not stop all of these.
    @Test(arguments: [
        "SELECT 1; SELECT 2", "KILL 5", "SET GLOBAL read_only = 0", "DELETE FROM t", "USE mysql", "COMMIT", "SELECT 1 INTO OUTFILE '/tmp/x'", "SELECT 1 INTO @a",
        "/*!50000 DELETE FROM t */", "SELECT 1 /*!50000 INTO OUTFILE '/tmp/x' */", "SELECT 'unclosed", "DELIMITER $$\nSELECT 1; DELETE FROM t$$", "CALL p()",
    ])
    func refusesWithoutAsking(sql: String) async throws {
        let server = try await FakeServer()
        let session = try await connect(server, .agent(readOnly: true))
        guard case .unsupported = await failure({ try await session.execute(sql, options: ExecuteOptions()) }) else { Issue.record("it ran"); return }
        #expect(server.userStatements.isEmpty)
    }

    @Test(arguments: ["(SELECT 1) UNION (SELECT 2)", "SHOW TABLES", "DESC t", "EXPLAIN SELECT 1", "VALUES ROW(1)", "TABLE t", "/* why */ SELECT `into` FROM t", "WITH a AS (SELECT 1) SELECT * FROM a"])
    func runsReads(sql: String) async throws {
        let server = try await FakeServer()
        _ = try await connect(server, .agent(readOnly: true)).execute(sql, options: ExecuteOptions())
        #expect(server.userStatements == ["START TRANSACTION READ ONLY", sql, "ROLLBACK"])
    }

    @Test func limitsTheTimeInTheServer() async throws {
        let mysql = try await FakeServer()
        let session = try await connect(mysql, .agent(readOnly: true))
        _ = try await session.execute("SELECT 1", options: ExecuteOptions(timeout: .seconds(30)))
        _ = try await session.execute("SELECT 1", options: ExecuteOptions(timeout: .seconds(30)))
        #expect(mysql.statements.filter { $0.contains("time") } == ["SET SESSION max_execution_time = 35000"], "sent once")

        let mariadb = try await FakeServer(.init(version: "5.5.5-10.11.6-MariaDB"))
        _ = try await connect(mariadb, .agent(readOnly: true)).execute("SELECT 1", options: ExecuteOptions(timeout: .seconds(30)))
        #expect(mariadb.statements.contains("SET SESSION max_statement_time = 35"))

        let old = try await FakeServer { sql, _ in sql.contains("max_execution_time") ? .error(1193, "Unknown system variable 'max_execution_time'") : nil }
        #expect(try await connect(old, .agent(readOnly: true)).execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }

    @Test(arguments: [UInt16(3024), 1969]) func timeLimitOfTheServer(code: UInt16) async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT 1" ? .error(code, "maximum statement execution time exceeded") : nil }
        let session = try await connect(server, .agent(readOnly: true))
        #expect(await failure { try await session.execute("SELECT 1", options: ExecuteOptions()) } == .timeout("maximum statement execution time exceeded"))
        #expect(server.userStatements.last == "ROLLBACK")
    }

    @Test func browsesInsideTheTransaction() async throws {
        let server = try await FakeServer { sql, _ in sql.hasPrefix("SELECT * FROM `t`") ? .rows([text], [["a"]]) : nil }
        let session = try await connect(server, .interactive(readOnly: true))
        #expect(try await session.browse(BrowseRequest(object: ObjectRef(name: "t"), limit: 10)).rows.count == 1)
        #expect(server.userStatements == ["START TRANSACTION READ ONLY", "SELECT * FROM `t` LIMIT 10", "ROLLBACK"])
    }

    @Test func refusesEdits() async throws {
        let server = try await FakeServer()
        let session = try await connect(server, .interactive(readOnly: true))
        let changes = ChangeSet(object: ObjectRef(name: "t"), columns: [ColumnInfo(name: "id", typeName: "int", kind: .integer)], changes: [.delete(identity: ["id": .int(1)])])
        guard case .unsupported = await failure({ try await session.apply(changes) }) else { Issue.record("it ran"); return }
        #expect(server.userStatements.isEmpty)
    }

    /// A session that cannot roll back is not used again.
    @Test func failedRollbackClosesTheSession() async throws {
        // The first one ends the trial of the connection.
        let count = Mutex(0)
        let server = try await FakeServer { sql, _ in
            guard sql == "ROLLBACK", count.withLock({ $0 += 1; return $0 }) > 1 else { return nil }
            return .error(1105, "Unknown error")
        }
        let session = try await connect(server, .agent(readOnly: true))
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
        #expect(await !session.isAlive)
    }
}

@Suite struct StatementShapeTests {
    @Test(arguments: [
        "SELECT * FROM t WHERE a = 'delete'", "SELECT replace(a, 'x', 'y'), count(*) FROM t", "SHOW TABLES", "SELECT ST_AsText(g) FROM t", "EXPLAIN SELECT 1",
        "SELECT t.`update` FROM t", "SELECT 1 -- update",
    ])
    func reads(sql: String) { #expect(StatementShape(sql).isRead) }

    @Test(arguments: [
        "UPDATE t SET a = 1", "WITH a AS (SELECT 1) UPDATE t SET a = 1", "SELECT * FROM t FOR UPDATE", "SELECT shop.f(1)", "SELECT `f`(1)", "SELECT my_function(1)",
        "/*!40101 SELECT 1 */", "", "SELECT 'a", "CALL p()",
    ])
    func others(sql: String) { #expect(!StatementShape(sql).isRead) }

    @Test func sessionChanges() {
        for sql in ["USE a", "SET NAMES utf8", "/*!40101 SET NAMES utf8 */", "CALL p()", "DROP DATABASE a"] { #expect(StatementShape(sql).mayChangeSession) }
        for sql in ["SELECT 1", "UPDATE t SET a = 1", "SHOW TABLES"] { #expect(!StatementShape(sql).mayChangeSession) }
    }

    @Test(arguments: [
        ("ANSI", ""), ("REAL_AS_FLOAT, ansi_quotes ,IGNORE_SPACE", "REAL_AS_FLOAT,IGNORE_SPACE"), ("PIPES_AS_CONCAT,ANSI_QUOTES,ORACLE,NO_KEY_OPTIONS", "PIPES_AS_CONCAT,NO_KEY_OPTIONS"),
    ])
    func modes(mode: String, compatible: String) {
        #expect(!SQLMode.isCompatible(mode))
        #expect(SQLMode.compatible(mode) == compatible)
        #expect(SQLMode.isCompatible(compatible))
    }
}
