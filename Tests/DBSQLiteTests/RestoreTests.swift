import DBCore
import DBLanguage
import Foundation
import Synchronization
import System
import Testing
@testable import DBSQLite

@Suite struct DatabaseRestoreTests {
    @Test func takesThePlaceOfEverything() async throws {
        let fixture = try DumpFixture(), copy = try await fixture.dump(DumpRequest(format: .sqliteDatabase)).path
        let target = try makeFile(fixture.folder, "CREATE TABLE mine (a); INSERT INTO mine VALUES (1);", name: "target.db")
        #expect(await message { try await fixture.restore(copy, as: .sqliteDatabase, into: target) }.hasPrefix("The database is not empty"))
        #expect(try OtherApp(target).values("mine", "a") == ["1"])

        // The same file goes on: whoever has it open sees the new contents, and no other file.
        let other = try OtherApp(target), identity = try DatabaseFile(target).identity
        let report = try await fixture.restore(copy, as: .sqliteDatabase, into: target, options: RestoreOptions(replacesExisting: true))
        #expect(try contents(target) == contents(fixture.path))
        #expect(try other.texts("SELECT count(*) FROM counted") == ["2"])
        #expect(try DatabaseFile(target).identity == identity)
        #expect(report.objects == 9 && report.warnings.isEmpty)
        #expect(fixture.folder.names == ["copy", "shop.db", "target.db"])
        // An empty database has nothing to lose.
        try await fixture.restore(copy, as: .sqliteDatabase, into: try fixture.empty("empty.db"))
        #expect(try contents(fixture.folder.path("empty.db")) == contents(fixture.path))
    }

    /// A target with a log keeps it, and cannot change the size of its pages.
    @Test func keepsTheLogAndThePagesOfTheTarget() async throws {
        let fixture = try DumpFixture()
        for (source, target) in [("DELETE", "WAL"), ("WAL", "DELETE"), ("WAL", "WAL")] {
            let file = try makeFile(fixture.folder, "PRAGMA page_size = 8192; PRAGMA journal_mode = \(source); CREATE TABLE t (a); INSERT INTO t VALUES (5);", name: "from-\(source)-\(target).db")
            let path = try makeFile(fixture.folder, "PRAGMA page_size = 1024; PRAGMA journal_mode = \(target); CREATE TABLE old (a); INSERT INTO old VALUES (zeroblob(100000));", name: "to-\(source)-\(target).db")
            let report = try await fixture.restore(file, as: .sqliteDatabase, into: path, options: RestoreOptions(replacesExisting: true))
            let app = try OtherApp(path)
            #expect(try app.values("t", "a") == ["5"] && app.texts("PRAGMA integrity_check") == ["ok"])
            #expect(try app.texts("PRAGMA journal_mode") == [target.lowercased()])
            #expect(report.warnings.count == (source == "WAL" ? 1 : 0))
        }
    }

    @Test func checksTheFileFirst() async throws {
        let fixture = try DumpFixture()
        let target = try makeFile(fixture.folder, "CREATE TABLE mine (a)", name: "target.db")
        var data = try Data(contentsOf: URL(filePath: fixture.path))
        for page in stride(from: 4096 * 2, to: data.count, by: 4096) { data.replaceSubrange(page..<(page + 200), with: Data(repeating: 0xEE, count: 200)) }
        let options = RestoreOptions(replacesExisting: true)
        for (name, bytes) in [("damaged", data), ("text", Data("CREATE TABLE t (a);".utf8)), ("cut", try Data(contentsOf: URL(filePath: fixture.path)).prefix(50)), ("nothing", Data())] {
            let path = try fixture.folder.write(bytes, to: name)
            await #expect(throws: DBError.self, "\(name)") { try await fixture.restore(path, as: .sqliteDatabase, into: target, options: options) }
        }
        #expect(try OtherApp(target).texts("SELECT name FROM sqlite_schema") == ["mine"])
        #expect(!fixture.folder.names.contains { $0.hasPrefix(AppIdentity.bundleIdentifier) })
    }

    @Test func changesNothingWhileAnotherAppUsesTheTarget() async throws {
        let fixture = try DumpFixture(), copy = try await fixture.dump(DumpRequest(format: .sqliteDatabase)).path
        let target = try makeFile(fixture.folder, "CREATE TABLE mine (a); INSERT INTO mine VALUES (1)", name: "target.db"), other = try OtherApp(target)
        for lock in ["BEGIN; SELECT * FROM mine", "BEGIN IMMEDIATE; INSERT INTO mine VALUES (2)"] {
            try other.run(lock)
            let text = await message { try await fixture.restore(copy, as: .sqliteDatabase, into: target, options: RestoreOptions(replacesExisting: true)) }
            #expect(text.hasPrefix("The file is in use by another app") && text.contains("The database is as it was."), "\(text)")
            try other.run("COMMIT")
        }
        #expect(try other.values("mine", "a") == ["1", "2"])
        #expect(try other.texts("PRAGMA integrity_check") == ["ok"])
    }

    @Test func needsAWritableSessionAndAnotherFile() async throws {
        let fixture = try DumpFixture()
        let copy = try await fixture.dump(DumpRequest(format: .sqliteDatabase)).path, options = RestoreOptions(replacesExisting: true)
        #expect(await message { try await fixture.restore(copy, as: .sqliteDatabase, into: fixture.path, options: options, purpose: .agent(readOnly: true)) } == "This connection is read-only.")
        #expect(await message { try await fixture.restore(fixture.path, as: .sqliteDatabase, into: fixture.path, options: options) } == "The file is the database itself. Choose another one.")
    }

    @Test func canBeCancelled() async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE big (a); INSERT INTO big SELECT hex(randomblob(400)) FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) SELECT i FROM n);
            """)
        let target = try makeFile(fixture.folder, "CREATE TABLE mine (a); INSERT INTO mine VALUES (1)", name: "target.db"), canceller = Canceller()
        let work = Task {
            try await fixture.restore(fixture.path, as: .sqliteDatabase, into: target, options: RestoreOptions(replacesExisting: true), progress: { progress in
                if progress.current == "Replacing the database" { canceller.cancel() }
            })
        }
        canceller.watch(work)
        await #expect(throws: DBError.cancelled) { try await work.value }
        #expect(try OtherApp(target).values("mine", "a") == ["1"])
        #expect(fixture.folder.names == ["shop.db", "target.db"])
    }

    /// The database already has the new contents, and nobody can undo it: “cancelled” would mean that it is as it was.
    @Test func aCancellationThatComesTooLateIsNotOne() async throws {
        let fixture = try DumpFixture(), canceller = Canceller(), target = try makeFile(fixture.folder, "CREATE TABLE mine (a)", name: "target.db")
        let work = Task {
            try await fixture.restore(fixture.path, as: .sqliteDatabase, into: target, options: RestoreOptions(replacesExisting: true), progress: { progress in
                if progress.current == "Replacing the database", progress.bytes == progress.totalBytes { canceller.cancel() }
            })
        }
        canceller.watch(work)
        #expect(try await work.value.objects == 9)
        #expect(try contents(target) == contents(fixture.path))
    }

    // MARK: Inspection

    @Test func saysWhatAFileHas() async throws {
        let fixture = try DumpFixture()
        func inspect(_ path: String) async throws -> DumpInspection {
            let file = try FileDescriptor.open(path, .readOnly)
            defer { try? file.close() }
            return try await SQLiteDatabaseFile.inspect(try DumpReader(file), folder: fixture.folder.url)
        }
        let inspection = try await inspect(fixture.path)
        #expect(inspection.format == .sqliteDatabase && inspection.engine == .sqlite && inspection.isDestructive && inspection.canReplace && !inspection.addsRows)
        #expect(inspection.source == "SQLite \(SQLiteLibrary.version)")
        #expect(inspection.objects == ["odd \"name", "compact", "counted", "log", "names", "notes", "search", "old", "places"])
        #expect(inspection.warnings == ["Everything in the database is replaced, also what the file does not have."])
        #expect(fixture.folder.names == ["shop.db"])
        #expect(SQLiteDatabaseFile.recognizes(try Data(contentsOf: URL(filePath: fixture.path))) && !SQLiteDatabaseFile.recognizes(Data("SQLite".utf8)))
        await #expect(throws: DBError.self) { try await inspect(try fixture.folder.write(Data("not one".utf8), to: "text")) }

        // Of somebody else, and made to exhaust the stack.
        let views = (1...2000).map { "CREATE VIEW v\($0) AS SELECT * FROM v\($0 - 1);" }.joined()
        #expect(try await inspect(try makeFile(fixture.folder, "BEGIN; CREATE TABLE v0 (a); \(views) COMMIT;", name: "deep.db")).objects.count == 2001)
    }
}

@Suite struct ScriptRestoreTests {
    private func restore(_ sql: String, into target: String, _ fixture: DumpFixture, options: RestoreOptions = .init()) async throws -> DumpReport {
        try await fixture.restore(try fixture.folder.write(Data(sql.utf8), to: "file.sql"), as: .sql, into: target, options: options)
    }

    @Test func aDumpComesBackTheSame() async throws {
        let fixture = try DumpFixture(), copy = try await fixture.dump(DumpRequest(format: .sql)).path, target = try fixture.empty()
        let report = try await fixture.restore(copy, as: .sql, into: target)
        #expect(try contents(target) == contents(fixture.path))
        #expect(report.objects == 9 && report.items == 12 && report.warnings.isEmpty)
        // Again: everything is there already.
        #expect(await message { try await fixture.restore(copy, as: .sql, into: target) }.contains("already exists. Nothing was changed."))
        try OtherApp(target).run("INSERT INTO counted (v) VALUES ('new'); CREATE TABLE mine (id INTEGER PRIMARY KEY AUTOINCREMENT); INSERT INTO mine VALUES (50)")
        try await fixture.restore(copy, as: .sql, into: target, options: RestoreOptions(replacesExisting: true))
        // What the file does not have stays as it was, with its counter.
        #expect(try OtherApp(target).texts("SELECT name || seq FROM sqlite_sequence ORDER BY name") == ["counted3", "mine50"])
        try OtherApp(target).run("DROP TABLE mine")
        #expect(try contents(target) == contents(fixture.path))
    }

    /// The lines of `sqlite3 .dump` of macOS, with its statistics.
    @Test func readsWhatSqlite3Writes() async throws {
        let fixture = try DumpFixture(), target = try fixture.empty()
        let report = try await restore("""
            /* WARNING: Script requires that SQLITE_DBCONFIG_DEFENSIVE be disabled */
            PRAGMA foreign_keys=OFF;
            BEGIN TRANSACTION;
            CREATE TABLE IF NOT EXISTS "t t"(id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT);
            INSERT INTO "t t" VALUES(1,replace('two\\nlines','\\n',char(10)));
            INSERT INTO "t t" VALUES(2,'a;b''--');
            CREATE TABLE IF NOT EXISTS 'other'(v);
            PRAGMA writable_schema=ON;
            ANALYZE sqlite_schema;
            INSERT INTO sqlite_stat1 VALUES('t t','i','2 1');
            INSERT INTO sqlite_stat4 VALUES('t t','i','1 1','0 0','0 0',X'0304');
            CREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);
            DELETE FROM sqlite_sequence;
            INSERT INTO sqlite_sequence VALUES('t t',9);
            CREATE INDEX i ON "t t"(v);
            CREATE TRIGGER g AFTER INSERT ON "t t" BEGIN DELETE FROM other; INSERT INTO other VALUES (new.v || ';'); END;
            PRAGMA writable_schema=OFF;
            COMMIT;
            """, into: target, fixture)
        let app = try OtherApp(target)
        #expect(try app.values("\"t t\"", "id", "v") == ["1|'two\nlines'", "2|'a;b''--'"])
        #expect(try app.texts("SELECT seq FROM sqlite_sequence") == ["9"])
        #expect(try app.texts("SELECT name FROM sqlite_schema WHERE type IN ('index', 'trigger') ORDER BY name") == ["g", "i"])
        #expect(report.objects == 2)
    }

    /// What this app writes must pass its own inspection, which decides before anything runs.
    @Test func theInspectionTakesTheDumps() async throws {
        let fixture = try DumpFixture()
        for (name, request) in [("whole", DumpRequest(format: .sql)), ("some", DumpRequest(format: .sql, objects: [ObjectRef(name: "counted"), ObjectRef(name: "odd \"name")])),
                                ("rows", DumpRequest(format: .sql, content: .dataOnly))] {
            let path = try await fixture.dump(request, to: name).path, file = try FileDescriptor.open(path, .readOnly)
            defer { try? file.close() }
            let inspection = try await SQLScriptInspector.inspect(try DumpReader(file))
            #expect(inspection.dump.engine == .sqlite && inspection.refusals.isEmpty, "\(name): \(inspection.refusals)")
            #expect(inspection.dump.objects.contains("counted"), "\(name): \(inspection.dump)")
        }
    }

    static let refusals: [(String, String)] = [
        (".read /etc/passwd\n", "“.read” is a command for the sqlite3 program"), (".shell touch /tmp/owned\nSELECT 1;", "“.shell” is a command for the sqlite3 program"),
        ("ATTACH '/tmp/other.db' AS o;", "another file"), ("ATTACH 'x' || 'y' AS o;", "another file"), ("VACUUM INTO '/tmp/copy.db';", ""), ("VACUUM;", "Line 3: "),
        ("DETACH main;", "Line 3: "), ("ROLLBACK; -- due to errors", "The dump is not complete"), ("SAVEPOINT a;", "It starts or ends a transaction"), ("BEGIN; CREATE TABLE y (a);", "The file is cut"),
        ("CREATE TEMP TABLE y (a);", "It has something temporary"), ("PRAGMA journal_mode=WAL;", "journal_mode"), ("PRAGMA wal_checkpoint;", "wal_checkpoint"),
        ("PRAGMA key='secret';", "Line 3: "), ("CREATE VIRTUAL TABLE y USING dbstat;", "It makes a virtual table of the kind “dbstat”"),
        ("INSERT INTO sqlite_schema(type,name,tbl_name,rootpage,sql)VALUES('table','f','f',0,'CREATE VIRTUAL TABLE f USING fts5(x)');", "The dump has a virtual table"),
        ("PRAGMA writable_schema=ON; UPDATE sqlite_schema SET sql='x';", "Line 3: "), ("SELECT * FROM sqlite_dbpage;", ""), ("SELECT fts3_tokenizer('simple');", "not allowed"),
        ("CREATE TABLE y (a); INSERT INTO y VALUES (1; ", ""), ("CREATE TABLE y (a) nonsense;", "Line 3: "), ("INSERT INTO nope VALUES (1);", "no such table: nope"),
        ("\u{0}", ""), ("INSERT INTO x VALUES ('never ends);", ""), ("DROP TABLE temp.x;", "Line 3: "),
    ]

    @Test(arguments: refusals) func refusesAndUndoesEverything(_ sql: String, _ reason: String) async throws {
        let fixture = try DumpFixture("CREATE TABLE x (a); INSERT INTO x VALUES (1);")
        let text = await message { _ = try await restore("CREATE TABLE before (a);\nDELETE FROM x;\n" + sql, into: fixture.path, fixture) }
        #expect((reason.isEmpty || text.contains(reason)) && text.contains("Nothing was changed."), "\(text)")
        #expect(try OtherApp(fixture.path).texts("SELECT name FROM sqlite_schema") == ["x"])
        #expect(try OtherApp(fixture.path).values("x", "a") == ["1"])
        #expect(!FileManager.default.fileExists(atPath: "/tmp/owned") && !FileManager.default.fileExists(atPath: "/tmp/copy.db") && !FileManager.default.fileExists(atPath: "/tmp/other.db"))
    }

    /// The inspection of the file refuses these too. If it did not, SQLite would.
    @Test func theGuardRefusesThemByItself() throws {
        let fixture = try DumpFixture("CREATE TABLE x (a)"), handle = try SQLiteHandle(path: fixture.path, role: .session(isReadOnly: false, isAgent: false))
        handle.guardian.mode = .restore
        for sql in ["ATTACH '\(fixture.folder.path("other.db"))' AS o", "VACUUM INTO '\(fixture.folder.path("other.db"))'", "BEGIN", "COMMIT", "SAVEPOINT a", "CREATE TEMP TABLE y (a)", "CREATE TEMP VIEW y AS SELECT 1",
                    "PRAGMA journal_mode = WAL", "PRAGMA foreign_keys = ON", "PRAGMA key = 'x'", "PRAGMA temp_store_directory = '/tmp'", "CREATE VIRTUAL TABLE y USING dbstat", "SELECT load_extension('x')"] {
            #expect(throws: DBError.self, "\(sql)") { try handle.run(sql) }
        }
        for sql in ["CREATE TABLE y (a PRIMARY KEY, b REFERENCES x)", "CREATE VIRTUAL TABLE f USING fts5(a)", "INSERT INTO f VALUES ('a')", "ANALYZE", "PRAGMA user_version = 3", "CREATE TRIGGER t AFTER INSERT ON y BEGIN DELETE FROM x; END",
                    "ALTER TABLE y ADD COLUMN c", "DROP TABLE f", "REINDEX"] { try handle.run(sql) }
        #expect(fixture.folder.names == ["shop.db"])
    }

    @Test func replacesTheRowsOfATableThatItOnlyFills() async throws {
        let fixture = try DumpFixture("CREATE TABLE x (a UNIQUE); CREATE TABLE y (a); INSERT INTO x VALUES (1), (2); INSERT INTO y VALUES (1); CREATE TRIGGER t AFTER DELETE ON x BEGIN DELETE FROM y; END;")
        let sql = "INSERT INTO x VALUES (2); INSERT INTO x VALUES (3);"
        #expect(await message { _ = try await restore(sql, into: fixture.path, fixture) }.contains("UNIQUE constraint failed"))
        _ = try await restore(sql, into: fixture.path, fixture, options: RestoreOptions(replacesExisting: true))
        #expect(try OtherApp(fixture.path).values("x", "a") == ["2", "3"])
        #expect(try OtherApp(fixture.path).values("y", "a") == ["1"])
    }

    @Test func saysTheLine() async throws {
        let fixture = try DumpFixture("CREATE TABLE x (a UNIQUE)")
        #expect(await message { _ = try await restore("INSERT INTO x VALUES (1);\n\nINSERT INTO x\nVALUES (1);", into: fixture.path, fixture) }
            == "Line 3: UNIQUE constraint failed: x.a. Nothing was changed. (SQLITE_CONSTRAINT_UNIQUE)")
    }

    @Test func tellsAboutRowsThatPointToNothing() async throws {
        let fixture = try DumpFixture("CREATE TABLE x (a)")
        let report = try await restore("PRAGMA foreign_keys=OFF; BEGIN; CREATE TABLE c (p REFERENCES p); INSERT INTO c VALUES (1), (2); CREATE TABLE p (id INTEGER PRIMARY KEY); INSERT INTO p VALUES (1); COMMIT;",
                                       into: fixture.path, fixture)
        #expect(report.warnings == ["1 row of “c” points to rows that do not exist. The file or the database already had them so."])
        #expect(report.items == 3)
    }

    @Test func keepsTheNumbersOfTheApp() async throws {
        let fixture = try DumpFixture("CREATE TABLE x (a)")
        _ = try await restore("PRAGMA user_version = 12; PRAGMA application_id = 99;", into: fixture.path, fixture)
        #expect(try OtherApp(fixture.path).texts("SELECT user_version || ' ' || application_id FROM pragma_user_version, pragma_application_id") == ["12 99"])
    }

    @Test func canBeCancelled() async throws {
        let fixture = try DumpFixture("CREATE TABLE x (a)"), canceller = Canceller()
        let file = try fixture.folder.write(Data(("CREATE TABLE y (a);\n" + String(repeating: "INSERT INTO y VALUES ('\(String(repeating: "x", count: 200))');\n", count: 100_000)).utf8), to: "file.sql")
        let work = Task {
            try await fixture.restore(file, as: .sql, into: fixture.path, progress: { if $0.bytes > 0 { canceller.cancel() } })
        }
        canceller.watch(work)
        await #expect(throws: DBError.cancelled) { try await work.value }
        #expect(try OtherApp(fixture.path).texts("SELECT name FROM sqlite_schema") == ["x"])
    }
}
