import DBCore
import Foundation
import System
import Testing
@testable import DBSQLite

@Suite struct ExecuteTests {
    let folder: Folder
    let path: String
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    @Test func runsSeveralStatementsAndGivesAResultForEach() async throws {
        let session = try await open(path)
        let results = try await session.execute("""
            CREATE TABLE t (a INTEGER PRIMARY KEY, b); -- made here
            INSERT INTO t (b) VALUES ('x'), ('y;z');
            UPDATE t SET b = 'w' WHERE a > 5;
            SELECT * FROM t; DELETE FROM t; ;
            """, options: ExecuteOptions())
        #expect(results.map(\.affectedRows) == [nil, 2, 0, nil, 2])
        #expect(results.map(\.commandTag) == ["OK", "OK", "OK", nil, "OK"])
        #expect(results[3].rows == [[.int(1), .text("x")], [.int(2), .text("y;z")]])
    }

    @Test func aFailureKeepsWhatRanBefore() async throws {
        let session = try await open(path)
        do {
            _ = try await session.execute("INSERT INTO customers (name) VALUES ('Zoe');\nSELECT 'ñ😀', nope FROM customers;\nDELETE FROM customers", options: ExecuteOptions())
            Issue.record("nothing failed")
        } catch DBError.server(let error) {
            #expect(error.code == "SQLITE_ERROR" && error.message == "no such column: nope")
            // In UTF-16, and in the whole text.
            #expect(error.position == 59)
        }
        #expect(try OtherApp(path).texts("SELECT count(*) FROM customers") == ["4"])
    }

    @Test func namesTheConstraint() async throws {
        let session = try await open(path)
        #expect(await message { _ = try await session.one("INSERT INTO customers (name, email) VALUES ('x', 'ada@example.com')") }
            == "UNIQUE constraint failed: customers.email (SQLITE_CONSTRAINT_UNIQUE)")
        #expect(await message { _ = try await session.one("INSERT INTO customers (name) VALUES (NULL)") } == "NOT NULL constraint failed: customers.name (SQLITE_CONSTRAINT_NOTNULL)")
        // SQLite only looks at them when each connection asks for it.
        #expect(await message { _ = try await session.one("INSERT INTO orders (customer) VALUES (99)") } == "FOREIGN KEY constraint failed (SQLITE_CONSTRAINT_FOREIGNKEY)")
        _ = try await session.one("DELETE FROM customers WHERE id = 1")
        #expect(try await session.value("SELECT count(*) FROM orders") == .int(1))
    }

    @Test func returningGivesTheRowsAndCountsThem() async throws {
        let session = try await open(path)
        let result = try await session.one("UPDATE customers SET notes = id RETURNING id", rowLimit: 1)
        #expect(result.affectedRows == 3 && result.rows.count == 1 && result.isTruncated && result.commandTag == nil)
        #expect(try OtherApp(path).values("customers", "notes") == ["1", "2", "3"])
    }

    @Test func aTransactionStaysOpenBetweenCalls() async throws {
        let session = try await open(path), other = try OtherApp(path)
        _ = try await session.one("BEGIN; DELETE FROM orders")
        #expect(try other.texts("SELECT count(*) FROM orders") == ["3"])
        // What the app reads for itself sees it too, and does not end it.
        #expect(try await session.count(ObjectRef(name: "orders"), filter: .none).value == 0)
        #expect(try await session.listObjects(schema: nil).count == 3)
        _ = try await session.one("ROLLBACK")
        #expect(try await session.value("SELECT count(*) FROM orders") == .int(3))
        _ = try await session.one("BEGIN; DELETE FROM orders; COMMIT")
        #expect(try other.texts("SELECT count(*) FROM orders") == ["0"])
    }

    @Test func saysWhenAnErrorEndsTheTransaction() async throws {
        let session = try await open(path)
        _ = try await session.one("BEGIN; DELETE FROM orders")
        #expect(await message { _ = try await session.one("INSERT OR ROLLBACK INTO customers (id, name) VALUES (1, 'x')") }
            == "UNIQUE constraint failed: customers.id. SQLite rolled back the open transaction. (SQLITE_CONSTRAINT_PRIMARYKEY)")
        #expect(try await session.value("SELECT count(*) FROM orders") == .int(3))
    }

    // MARK: Agents that can write

    @Test func anAgentWritesOnlyInItsFile() async throws {
        let other = try makeFile(folder, "CREATE TABLE secrets (a)", name: "other.db")
        let session = try await open(path, .agent(readOnly: false))
        #expect(try await session.one("UPDATE customers SET notes = 'seen' WHERE id = 1").affectedRows == 1)
        _ = try await session.one("CREATE TABLE extra (a); DROP TABLE extra; VACUUM; ANALYZE; REINDEX")
        for attack in ["ATTACH '\(other)' AS o", "ATTACH '\(folder.path("new.db"))' AS o", "VACUUM INTO '\(folder.path("new.db"))'", "ATTACH 'x' || 'y' AS o",
                       "PRAGMA temp_store_directory = '/tmp'", "PRAGMA database_list", "PRAGMA key = 'x'", "SELECT * FROM sqlite_dbpage", "SELECT fts3_tokenizer('simple')",
                       "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = 'x'"] {
            await #expect(throws: DBError.self) { try await session.execute(attack, options: ExecuteOptions()) }
        }
        #expect(folder.names == ["other.db", "shop.db"])
        #expect(try OtherApp(path).values("customers", "notes") == ["'seen'", "'x'", "4"])
    }

    /// Its session ends with the request, so the changes would be lost without a word.
    @Test func anAgentCannotLeaveATransactionOpen() async throws {
        let session = try await open(path, .agent(readOnly: false))
        let text = await message { _ = try await session.one("BEGIN; DELETE FROM orders") }
        #expect(text == "The statements left a transaction open. It was rolled back, so nothing of it was saved. End it with COMMIT.")
        #expect(try OtherApp(path).texts("SELECT count(*) FROM orders") == ["3"])
        _ = try await session.one("BEGIN; DELETE FROM orders; COMMIT")
        #expect(try OtherApp(path).texts("SELECT count(*) FROM orders") == ["0"])
    }

    /// TX-1
    @Test func inATransactionItIsAllOrNothing() async throws {
        let session = try await open(path, .agent(readOnly: false)), atomic = ExecuteOptions(isAtomic: true)
        let error = await message { _ = try await session.execute("DELETE FROM orders; INSERT INTO nope VALUES (1)", options: atomic) }
        #expect(error.hasPrefix("no such table: nope"))
        #expect(try OtherApp(path).texts("SELECT count(*) FROM orders") == ["3"])
        for text in ["DELETE FROM orders; COMMIT; DELETE FROM customers", "DELETE FROM orders; COMMIT"] { #expect(await message { _ = try await session.execute(text, options: atomic) } != nil) }
        #expect(try OtherApp(path).texts("SELECT count(*) FROM customers") == ["3"])
        #expect(try await session.execute("UPDATE customers SET notes = 1; SELECT count(*) FROM customers", options: atomic).map(\.affectedRows) == [3, nil])
        #expect(try OtherApp(path).values("customers", "notes") == ["1", "1", "1"])
        // Nothing stays open.
        _ = try await session.one("VACUUM")
    }

    @Test func aPersonCanUseOtherFiles() async throws {
        let other = try makeFile(folder, "CREATE TABLE more (a); INSERT INTO more VALUES (5)", name: "other.db")
        let session = try await open(path)
        #expect(try await session.one("ATTACH '\(other)' AS o; SELECT a FROM o.more").rows == [[.int(5)]])
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["customers", "orders", "spent"])
        _ = try await session.one("DETACH o; VACUUM INTO '\(folder.path("copy.db"))'")
        #expect(try OtherApp(folder.path("copy.db")).texts("SELECT count(*) FROM customers") == ["3"])
    }

    // MARK: The session

    @Test func isOneDatabase() async throws {
        let session = try await SQLiteDriver.connect(config: ConnectionConfig(name: "Shop", engine: .sqlite, service: .file(SQLiteFile(path: path))),
                                                     purpose: .interactive(readOnly: false), connectTimeout: .seconds(1))
        #expect(session.engine == .sqlite && session.purpose == .interactive(readOnly: false))
        #expect(await session.serverInfo.product == "SQLite")
        #expect(try await session.listDatabases().isEmpty)
        #expect(try await session.listSchemas().isEmpty)
        #expect(await session.currentDatabase == nil)
        try await session.ping()
        await #expect(throws: DBError.self) { try await session.useDatabase("other") }
        #expect(await session.isAlive)
        await session.close()
        await session.close()
        #expect(await !session.isAlive)
        await #expect(throws: DBError.connection("The session is closed.")) { try await session.ping() }
        await #expect(throws: DBError.connection("The session is closed.")) { try await session.execute("SELECT 1", options: ExecuteOptions()) }
    }

    @Test func knowsWhichFilesAreOpen() async throws {
        #expect(link(path, folder.path("link.db")) == 0)
        let file = try FileDescriptor.open(folder.path("link.db"), .readOnly), other = try makeOutput(folder, "other")
        #expect(!SQLiteDriver.isOpen(file))
        let first = try await open(path), second = try await open(path, .interactive(readOnly: true))
        #expect(SQLiteDriver.isOpen(file) && !SQLiteDriver.isOpen(other))
        await first.close()
        #expect(SQLiteDriver.isOpen(file))
        await second.close()
        #expect(!SQLiteDriver.isOpen(file))
        try file.close()
        try other.close()
    }

    /// The usual way to keep a full-text index up to date. The schema is not trusted, and these are still harmless.
    @Test func triggersCanWriteInVirtualTables() async throws {
        try OtherApp(path).run("""
            CREATE VIRTUAL TABLE names USING fts5(name, content='customers', content_rowid='id'); INSERT INTO names(names) VALUES ('rebuild');
            CREATE VIRTUAL TABLE old USING fts4(name); CREATE VIRTUAL TABLE boxes USING rtree(id, a, b);
            CREATE TRIGGER added AFTER INSERT ON customers BEGIN
                INSERT INTO names (rowid, name) VALUES (new.id, new.name); INSERT INTO old (docid, name) VALUES (new.id, new.name); INSERT INTO boxes VALUES (new.id, 0, new.id);
            END;
            CREATE TRIGGER removed AFTER DELETE ON customers BEGIN INSERT INTO names (names, rowid, name) VALUES ('delete', old.id, old.name); END;
            CREATE VIEW found AS SELECT id, highlight(names, 0, '<', '>') AS name FROM names JOIN customers ON id = names.rowid WHERE names MATCH 'zoe';
            """)
        let session = try await open(path)
        _ = try await session.one("INSERT INTO customers (id, name) VALUES (9, 'Zoe'); DELETE FROM customers WHERE id = 1")
        for table in ["names WHERE names MATCH 'zoe'", "old WHERE old MATCH 'zoe'", "boxes"] { #expect(try await session.value("SELECT count(*) FROM \(table)") == .int(1)) }
        #expect(try await session.value("SELECT count(*) FROM names WHERE names MATCH 'ada'") == .int(0))
        let agent = try await open(path, .agent(readOnly: false))
        #expect(try await agent.one("INSERT INTO customers (name) VALUES ('Zoe B')").affectedRows == 1)
        #expect(await message { _ = try await session.one("SELECT * FROM found") }.hasPrefix("The schema of the file uses highlight(), which SQLite does not allow"))
    }

    @Test func onlyOpensFiles() async throws {
        let config = ConnectionConfig(name: "D1", engine: .sqlite, service: .d1(D1Database(accountID: "a", databaseID: "b")))
        await #expect(throws: ConnectionProblem.wrongService) { try await SQLiteDriver.connect(config: config, purpose: .agent(readOnly: true), connectTimeout: .seconds(1)) }
    }
}
