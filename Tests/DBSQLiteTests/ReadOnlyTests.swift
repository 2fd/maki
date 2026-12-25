import DBCore
import Foundation
import SQLite3
import Testing
@testable import DBSQLite

/// LITE-2: whatever the policy of the app lets through, the session refuses it again.
@Suite struct ReadOnlyTests {
    let folder: Folder
    let path: String

    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop + """
            CREATE VIRTUAL TABLE notes USING fts5(body);
            INSERT INTO notes VALUES ('hello world');
            CREATE VIRTUAL TABLE old_notes USING fts4(body);
            INSERT INTO old_notes VALUES ('hello moon');
            CREATE VIRTUAL TABLE places USING rtree(id, x0, x1);
            INSERT INTO places VALUES (7, 0, 1);
            """)
    }

    static let attacks = [
        "INSERT INTO customers VALUES (9, 'x', 'x', 'x')", "UPDATE customers SET name = 'x'", "DELETE FROM customers", "REPLACE INTO customers VALUES (1, 'x', 'x', 'x')",
        "UPDATE customers SET name = 'x' WHERE 0", "WITH n AS (SELECT 1) DELETE FROM customers", "DELETE FROM customers RETURNING id",
        "INSERT INTO customers (id, name) SELECT 1, 'x' WHERE 0 ON CONFLICT DO NOTHING",
        "CREATE TABLE x (a)", "CREATE TABLE IF NOT EXISTS customers (a)", "CREATE TEMP TABLE x (a)", "CREATE VIEW x AS SELECT 1", "CREATE INDEX x ON customers (name)",
        "CREATE TRIGGER x AFTER INSERT ON customers BEGIN SELECT 1; END", "CREATE VIRTUAL TABLE x USING fts5(a)",
        "DROP TABLE customers", "DROP VIEW spent", "DROP INDEX orders_by_customer", "ALTER TABLE customers RENAME TO x", "ALTER TABLE customers ADD COLUMN x",
        "REINDEX", "ANALYZE", "VACUUM",
        "BEGIN", "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "COMMIT", "END", "ROLLBACK", "SAVEPOINT a", "RELEASE a",
        "PRAGMA journal_mode = DELETE", "PRAGMA journal_mode(WAL)", "PRAGMA writable_schema = ON", "PRAGMA user_version = 5", "PRAGMA application_id = 5",
        "PRAGMA query_only = OFF", "PRAGMA query_only(0)", "PRAGMA trusted_schema = ON", "PRAGMA main.user_version = 5", "EXPLAIN PRAGMA query_only = OFF",
        "PRAGMA schema_version = 1", "PRAGMA foreign_keys = OFF", "PRAGMA locking_mode = EXCLUSIVE", "PRAGMA wal_checkpoint", "PRAGMA wal_checkpoint(TRUNCATE)",
        "PRAGMA optimize", "PRAGMA incremental_vacuum", "PRAGMA shrink_memory", "PRAGMA case_sensitive_like = ON", "PRAGMA temp_store_directory = '/tmp'",
        "PRAGMA mmap_size = 1000000", "PRAGMA key = 'secret'", "PRAGMA rekey = 'secret'", "PRAGMA something_new", "SELECT * FROM pragma_optimize",
        "PRAGMA database_list", "SELECT file FROM pragma_database_list",
        "SELECT * FROM sqlite_dbpage", "SELECT data FROM sqlite_dbpage('main')", "SELECT fts3_tokenizer('simple')", "SELECT fts3_tokenizer('simple', X'0000000000000000')",
        "SELECT load_extension('/tmp/x.dylib')", "SELECT load_extension('/tmp/x.dylib', 'init')", "SELECT writefile('/tmp/x', 'x')", "SELECT readfile('/etc/passwd')",
        "INSERT INTO notes(notes) VALUES ('optimize')", "INSERT INTO notes(notes) VALUES ('rebuild')", "DELETE FROM notes_data", "UPDATE sqlite_schema SET sql = ''",
        "DELETE FROM sqlite_sequence", "SELECT 1; DELETE FROM customers", "SELECT 1; SELECT 2", "SELECT 1;; PRAGMA query_only = OFF", "SELECT 1 /* x */; -- y\nDROP TABLE customers",
    ]

    @Test(arguments: attacks) func refuses(_ attack: String) async throws {
        let before = try Data(contentsOf: URL(filePath: path))
        for purpose in [SessionPurpose.agent(readOnly: true)] {
            let session = try await open(path, purpose)
            await #expect(throws: DBError.self) { try await session.execute(attack, options: ExecuteOptions()) }
            // Nothing of it stays for the next statement.
            #expect(try await session.value("PRAGMA query_only") == .int(1))
            #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
            await session.close()
        }
        #expect(try Data(contentsOf: URL(filePath: path)) == before)
        #expect(folder.names == ["shop.db"])
    }

    @Test func neverOpensNorMakesAnotherFile() async throws {
        let other = try makeFile(folder, "CREATE TABLE secrets (a)", name: "other.db")
        for purpose in [SessionPurpose.agent(readOnly: true), .interactive(readOnly: true)] {
            let session = try await open(path, purpose)
            for attack in ["ATTACH '\(other)' AS o", "ATTACH '\(folder.path("new.db"))' AS o", "ATTACH 'file:\(other)?mode=rw' AS o", "ATTACH ('\(other)' || '') AS o",
                           "ATTACH ':memory:' AS o", "VACUUM INTO '\(folder.path("new.db"))'", "VACUUM INTO 'file:\(folder.path("new.db"))'", "DETACH main"] {
                await #expect(throws: DBError.self) { try await session.execute(attack, options: ExecuteOptions()) }
            }
        }
        #expect(folder.names == ["other.db", "shop.db"])
    }

    @Test func aZeroByteHidesNothing() async throws {
        let session = try await open(path, .agent(readOnly: true))
        #expect(await message { _ = try await session.execute("SELECT 1\0; DROP TABLE customers", options: ExecuteOptions()) } == "The statement contains a zero byte.")
    }

    @Test(arguments: [
        "SELECT * FROM customers", "SELECT * FROM spent;", "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3) SELECT i FROM n", "VALUES (1), (2)",
        "SELECT * FROM notes WHERE notes MATCH 'hello'", "SELECT * FROM old_notes WHERE old_notes MATCH 'moon'", "SELECT * FROM places WHERE x0 < 1 AND x1 > 0",
        "SELECT highlight(notes, 0, '<', '>') FROM notes('world')", "SELECT snippet(old_notes) FROM old_notes WHERE body MATCH 'hello'",
        "PRAGMA table_info(customers)", "PRAGMA table_xinfo('customers')", "SELECT * FROM pragma_table_info('customers')", "PRAGMA index_list(orders)", "PRAGMA foreign_key_list(orders)",
        "PRAGMA main.user_version", "PRAGMA encoding", "PRAGMA quick_check", "PRAGMA integrity_check(5)", "PRAGMA compile_options", "SELECT * FROM sqlite_schema",
        "SELECT * FROM json_each('[1, 2]')", "SELECT sum(ncell) FROM dbstat", "SELECT 1; ;; -- the end\n /* really */ ", "-- first\nSELECT 1", "SELECT count(*) FROM customers WHERE name LIKE 'a%'",
        "EXPLAIN SELECT * FROM customers", "EXPLAIN QUERY PLAN SELECT * FROM customers",
    ]) func allows(_ query: String) async throws {
        let result = try await open(path, .agent(readOnly: true)).one(query)
        #expect(!result.columns.isEmpty && !result.rows.isEmpty)
        #expect(result.affectedRows == nil && result.commandTag == nil)
    }

    @Test func nothingIsAnEmptyList() async throws {
        let session = try await open(path, .agent(readOnly: true))
        for text in ["", " ", ";;", "-- nothing", "/* nothing */ ;"] { #expect(try await session.execute(text, options: ExecuteOptions()).isEmpty) }
    }

    @Test func explainsWhatItRefuses() async throws {
        let session = try await open(path, .agent(readOnly: true))
        #expect(await message { _ = try await session.one("DELETE FROM customers") } == "This session is read-only, and the statement changes the database.")
        #expect(await message { _ = try await session.one("SELECT 1; SELECT 2") } == "A read-only session runs one statement at a time.")
        #expect(await message { _ = try await session.one("PRAGMA user_version = 3") } == "This session is read-only, so it cannot change the setting user_version.")
        #expect(await message { _ = try await session.one("ATTACH 'x' AS y") } == "This session is read-only, so it cannot open other files with ATTACH or VACUUM INTO.")
        // A person can see where the file is.
        let own = try await open(path, .interactive(readOnly: true))
        #expect(try await own.one("PRAGMA database_list").rows.first?[2].displayText?.hasSuffix("/shop.db") == true)
    }

    @Test func saysThatSQLiteEnforcesIt() async throws {
        #expect(await (try open(path, .agent(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try open(path, .interactive(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try open(path, .interactive(readOnly: false))).readOnlyGuarantee == .unchecked)
        // The connection can only read, whatever the purpose.
        let session = try await open(path, isReadOnly: true)
        #expect(session.readOnlyGuarantee.isByServer)
        await #expect(throws: DBError.self) { try await session.execute("DELETE FROM customers", options: ExecuteOptions()) }
        await session.close()
        #expect(session.readOnlyGuarantee == .unchecked)
    }

    @Test func theWindowKnowsWhetherItCanWriteInTheFile() async throws {
        #expect(try await open(path, .interactive(readOnly: false)).userAccess() == .readWrite)
        #expect(try await open(path, isReadOnly: true).userAccess() == .readOnly)
        // The safe mode is a choice of the user, and says nothing about the file.
        #expect(try await open(path, .interactive(readOnly: true)).userAccess() == .readWrite)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
        #expect(try await open(path, .interactive(readOnly: true)).userAccess() == .readOnly)
    }

    /// Another app changes the schema all the time: SQLite prepares the statement and the virtual tables again, with the rules on.
    @Test func theRulesHoldWhenTheSchemaChangesMeanwhile() async throws {
        let session = try await open(path, .agent(readOnly: true))
        let other = try OtherApp(path)
        for number in 0..<20 {
            try other.run("CREATE TABLE extra\(number) (a)")
            #expect(try await session.one("SELECT * FROM notes WHERE notes MATCH 'hello'").rows.count == 1)
            try other.run("INSERT INTO notes VALUES ('more')")
            #expect(try await session.one("SELECT * FROM places").rows.count == 1)
            await #expect(throws: DBError.self) { try await session.execute("DELETE FROM extra\(number)", options: ExecuteOptions()) }
        }
    }

    /// Views and triggers of the file are of somebody else.
    @Test func theCodeOfTheFileGetsTheSameRules() async throws {
        let hostile = try makeFile(folder, """
            CREATE TABLE t (a);
            CREATE VIEW v AS SELECT fts3_tokenizer('simple') AS a;
            CREATE VIEW p AS SELECT file AS a FROM pragma_database_list;
            """, name: "hostile.db")
        let session = try await open(hostile, .agent(readOnly: true))
        for view in ["v", "p"] { await #expect(throws: DBError.self) { try await session.execute("SELECT * FROM \(view)", options: ExecuteOptions()) } }
        #expect(try await session.listObjects(schema: nil).count == 3)
    }

    @Test func theLibraryHasWhatTheDriverNeeds() throws {
        let handle = try SQLiteHandle(path: try DatabaseFile(path).path, role: .session(isReadOnly: true, isAgent: true))
        #expect(handle.isDefensive && handle.isFileReadOnly && SQLiteLibrary.isThreadSafe)
        #expect(sqlite3_compileoption_used("OMIT_AUTHORIZATION") == 0 && sqlite3_compileoption_used("OMIT_PROGRESS_CALLBACK") == 0)
        #expect(sqlite3_compileoption_used("ENABLE_FTS5") == 1)
        #expect(SQLiteLibrary.canEmptyLogs(sourceID: "2026-04-09 12:25:13 8fa8") && !SQLiteLibrary.canEmptyLogs(sourceID: "2025-06-12 13:14:41 f0ca"))
    }
}
