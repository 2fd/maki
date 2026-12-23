import DBCore
import DBLanguage
import Foundation
import Testing

@Suite struct SQLiteScriptTests {
    private func inspect(_ text: String, _ dialect: SQLDialect? = .sqlite) async throws -> SQLScriptInspection {
        let file = try temporaryFile(Data(text.utf8))
        defer { try? file.close() }
        return try await SQLScriptInspector.inspect(DumpReader(file), dialect: dialect)
    }

    /// Written by the `sqlite3` of macOS 27, without its full-text table.
    private static let dump = """
        /* WARNING: Script requires that SQLITE_DBCONFIG_DEFENSIVE be disabled */
        PRAGMA foreign_keys=OFF;
        BEGIN TRANSACTION;
        CREATE TABLE t(id integer primary key autoincrement, b text, "weird name" blob);
        INSERT INTO t VALUES(1,unistr('a\\u000ab''c'),x'00ff');
        INSERT INTO t VALUES(2,NULL,'x\\y; DROP TABLE t; --');
        CREATE TABLE IF NOT EXISTS 'other one'(x);
        INSERT INTO "other one" VALUES(replace('a\\nb','\\n',char(10)));
        PRAGMA writable_schema=ON;
        ANALYZE sqlite_schema;
        INSERT INTO sqlite_stat1 VALUES('t','i','2 1');
        CREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);
        DELETE FROM sqlite_sequence;
        INSERT INTO sqlite_sequence VALUES('t',2);
        CREATE VIEW v as select 1;
        CREATE TRIGGER tr after insert on t begin select 1; delete from t where id = 5; end;
        CREATE INDEX i on t(b);
        PRAGMA writable_schema=OFF;
        COMMIT;

        """

    @Test func readsEachStatementOfADump() throws {
        let whole = try read(Self.dump, .sqlite)
        #expect(whole.count == 18)
        #expect(whole[4] == .statement("INSERT INTO t VALUES(2,NULL,'x\\y; DROP TABLE t; --')"))
        #expect(whole[14] == .statement("CREATE TRIGGER tr after insert on t begin select 1; delete from t where id = 5; end"))
        // The window can end in the middle of anything.
        for size in [1, 7, 64, 333] { #expect(try read(Self.dump, .sqlite, chunkSize: size) == whole, "\(size)") }
    }

    @Test func aCutFileIsAnError() throws {
        #expect(try readError("INSERT INTO t VALUES('a", .sqlite)?.contains("never ends") == true)
        #expect(try readError("INSERT INTO [t VALUES(1)", .sqlite)?.contains("never ends") == true)
        #expect(try readError("SELECT 1;\0", .sqlite)?.contains("zero byte") == true)
    }

    @Test func aUsualDumpOnlyHasWhatMatters() async throws {
        for dialect in [SQLDialect.sqlite, nil] {
            let inspection = try await inspect(Self.dump, dialect)
            #expect(inspection.dump.engine == .sqlite && inspection.dump.format == .sql)
            #expect(inspection.dump.objects == ["t", "other one", "v"])
            #expect(inspection.refusals.isEmpty && !inspection.dump.isDestructive && inspection.fitsInOneTransaction, "\(inspection)")
            // `sqlite3` writes this only for a name that needs quotes, and it is true for any engine.
            #expect(inspection.dump.warnings.count == 1 && inspection.dump.warnings[0].hasPrefix("The file creates other one only if it does not exist."))
        }
        #expect(try await inspect("PRAGMA defer_foreign_keys=TRUE;\nCREATE TABLE a (b);", nil).dump.engine == .sqlite)
        #expect(try await inspect("PRAGMA foreign_keys=OFF;\nCREATE VIRTUAL TABLE IF NOT EXISTS docs USING fts5(a, b);\nPRAGMA user_version = 5;\nPRAGMA main.application_id=7;").refusals.isEmpty)
    }

    @Test(arguments: [
        ("ATTACH 'x.db' AS y;", "opens or closes another file"), ("DETACH y;", "opens or closes another file"), ("VACUUM;", "another file"), ("VACUUM INTO 'x.db';", "another file"),
        (".read other.sql\nSELECT 1;", "“.read” is a command for the sqlite3 program"), (".shell rm -rf ~\n", "“.shell” is a command"), ("CREATE TABLE a (b);\nROLLBACK; -- due to errors", "The dump is not complete"),
        ("INSERT INTO sqlite_schema(type,name,tbl_name,rootpage,sql)VALUES('table','f','f',0,'x');", "by hand in the schema"), ("INSERT INTO 'sqlite_master' VALUES(1);", "by hand in the schema"), ("DELETE FROM sqlite_schema;", "by hand in the schema"),
        ("UPDATE main.sqlite_master SET sql = 'x';", "by hand in the schema"), ("INSERT INTO other.t VALUES(1);", "INSERT INTO other.t is about another database"), ("CREATE TABLE other.t (a);", "about another database"), ("DROP TABLE IF EXISTS main.a;\nDROP TABLE 'temp'.b;", "about another database"),
        ("INSERT INTO t VALUES(load_extension('x'));", "load_extension is not allowed"), ("SELECT load_extension('x');", "load_extension is not allowed"), ("INSERT INTO t VALUES(1, readfile('/etc/passwd'));", "readfile is not allowed"), ("SELECT [writefile]('a', 'b');", "writefile is not allowed"),
        ("CREATE VIRTUAL TABLE a USING csv(filename='/etc/passwd');", "of the kind “csv”"), ("CREATE VIRTUAL TABLE a USING 'dbdata';", "of the kind “dbdata”"), ("PRAGMA journal_mode=DELETE;", "PRAGMA journal_mode changes a setting"), ("PRAGMA key = 'secret';", "PRAGMA key changes a setting"),
        ("PRAGMA main.synchronous(0);", "PRAGMA synchronous changes a setting"), ("PRAGMA;", "cannot read what this PRAGMA does"),
    ])
    func refusesWhatIsNotOfTheDatabase(_ text: String, _ reason: String) async throws {
        let inspection = try await inspect(text)
        #expect(inspection.refusals.contains { $0.contains(reason) }, "\(inspection.refusals)")
        #expect(!inspection.refusals.joined().contains("secret"))
        // The restore also asks each item.
        let content = try ScriptContent(Data(text.utf8), .sqlite)
        #expect(content.items.contains { $0.refusal?.contains(reason) == true })
    }

    @Test(arguments: [
        ("DROP TABLE t;", true, nil), ("DROP TABLE IF EXISTS t;\nCREATE TABLE t (a);", true, nil), ("INSERT OR REPLACE INTO t VALUES(1);", true, nil), ("REPLACE INTO t VALUES(1);", true, nil), ("INSERT OR IGNORE INTO t VALUES(1);", false, nil),
        ("UPDATE OR FAIL t SET a = 1;", true, "UPDATE t changes rows that already exist"), ("DELETE FROM t;", true, "DELETE FROM t is not usual"), ("INSERT INTO t VALUES(1) ON CONFLICT DO UPDATE SET a = 2;", true, "changes rows that already exist"),
        ("INSERT INTO t SELECT * FROM u;", false, "saves the result of a query"), ("CREATE TABLE a AS SELECT 1;", false, "saves the result of a query"), ("INSERT INTO t VALUES(my_function(1));", false, "calls the function my_function"), ("ALTER TABLE t DROP COLUMN a;", true, "deletes the column a"),
        ("ALTER TABLE t RENAME TO u;", true, "TABLE t"), ("CREATE TEMP TABLE a (b);", false, "is not usual in a dump"), ("SELECT 1;", false, "is not usual in a dump"), ("PRAGMA integrity_check;", false, "is not usual in a dump"), ("WITH a AS (SELECT 1) DELETE FROM t;", true, "is not usual in a dump"),
    ] as [(String, Bool, String?)])
    func saysWhatIsNotUsual(_ text: String, _ isDestructive: Bool, _ warning: String?) async throws {
        let inspection = try await inspect(text)
        #expect(inspection.dump.isDestructive == isDestructive && inspection.refusals.isEmpty, "\(inspection)")
        if let warning { #expect(inspection.dump.warnings.contains { $0.contains(warning) }, "\(inspection.dump.warnings)") }
    }

    /// This app writes them, for what a literal cannot say.
    @Test func valuesOfADumpAreNoWarning() async throws {
        #expect(try await inspect("CREATE TABLE t (a);\nINSERT INTO t VALUES(CAST(X'ff00' AS TEXT));\nINSERT INTO t VALUES(replace('a\nb','\n',char(10)));").dump.warnings.isEmpty)
    }

    @Test func countsTheTablesThatItOnlyFills() async throws {
        #expect(try await inspect("INSERT INTO t VALUES(1);").dump.addsRows == true)
        #expect(try await inspect("CREATE TABLE 't' (a);\nINSERT INTO t VALUES(1);\nINSERT INTO sqlite_sequence VALUES('t', 1);").dump.addsRows == false)
        #expect(try await inspect("DROP TABLE t;").dump.warnings.contains { $0.contains("DROP TABLE t") })
    }

    /// Names in a file are as SQLite sees them, so nothing about a table can hide behind the way to write it.
    @Test func everyFormOfANameIsTheSame() async throws {
        for name in ["t", "\"t\"", "[t]", "`t`", "'t'", "main.t", "main.[t]", "'main'.'t'"] {
            let inspection = try await inspect("CREATE TABLE t (a);\nINSERT INTO \(name) VALUES(1);\nDROP TABLE \(name);")
            #expect(inspection.dump.isDestructive && inspection.refusals.isEmpty, "\(name)")
            #expect(try await inspect("INSERT INTO \(name) VALUES(1);").dump.objects.last?.hasSuffix("t") == true)
        }
    }
}
