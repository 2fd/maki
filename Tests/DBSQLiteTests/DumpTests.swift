import DBCore
import Foundation
import Synchronization
import System
import Testing
@testable import DBSQLite

extension String {
    /// Everything that a table can have.
    static let everything = """
        PRAGMA user_version = 7;
        CREATE TABLE "odd ""name" (a, "b c" TEXT, made AS (a * 2), kept INTEGER AS (a + 1) STORED, last);
        INSERT INTO "odd ""name" (a, "b c", last) VALUES (1, 'it''s', NULL), (2.5, 'two\nlines -- and '';''', X'00FF'), (9223372036854775807, CAST(X'610062' AS TEXT), 9e999), (-9223372036854775808, CAST(X'61FF' AS TEXT), 1e-300);
        CREATE TABLE compact (a TEXT, b INTEGER, c, PRIMARY KEY (b DESC, a)) WITHOUT ROWID;
        INSERT INTO compact VALUES ('x', 1, 'one'), ('y', 1, 'two'), ('x', 2, NULL);
        CREATE TABLE counted (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT) STRICT;
        INSERT INTO counted (v) VALUES ('a'), ('b'), ('c'); DELETE FROM counted WHERE id = 3;
        CREATE INDEX by_v ON counted (v DESC) WHERE v <> ''; -- the index
        CREATE TABLE log (what, at DEFAULT 'now');
        CREATE TRIGGER logs AFTER INSERT ON counted WHEN new.v <> ';' BEGIN INSERT INTO log (what) VALUES ('new; ' || new.v); SELECT CASE WHEN 1 THEN 2 END; END;
        CREATE VIEW names AS SELECT v FROM counted;
        CREATE TRIGGER through INSTEAD OF INSERT ON names BEGIN INSERT INTO counted (v) VALUES (new.v); END;
        CREATE VIRTUAL TABLE notes USING fts5(body, tag UNINDEXED, tokenize = 'porter');
        INSERT INTO notes (rowid, body, tag) VALUES (5, 'running far', 'x'), (9, 'gone secret', 'y'); DELETE FROM notes WHERE rowid = 9;
        CREATE VIRTUAL TABLE search USING fts5(v, content='counted', content_rowid='id');
        INSERT INTO search(search) VALUES ('rebuild');
        CREATE VIRTUAL TABLE old USING fts4(body); INSERT INTO old (docid, body) VALUES (3, 'hello moon');
        CREATE VIRTUAL TABLE places USING rtree(id, x0, x1, +label); INSERT INTO places VALUES (7, 0.5, 1.5, 'home');
        """
}

/// What a database has, to compare two of them.
func contents(_ path: String) throws -> [String] {
    let app = try OtherApp(path)
    return try app.texts("SELECT type || ' ' || name || ' ' || sql FROM sqlite_schema WHERE sql NOT NULL AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'notes_*' AND name NOT GLOB 'search_*' AND name NOT GLOB 'old_*' AND name NOT GLOB 'places_*' ORDER BY type, name")
        + (try app.values("\"odd \"\"name\"", "a", "\"b c\"", "CAST(\"b c\" AS BLOB)", "made", "kept", "last", order: "a"))
        + (try app.values("compact", "a", "b", "c", order: "b, a")) + (try app.values("counted", "id", "v")) + (try app.values("log", "what", "at"))
        + (try app.values("sqlite_sequence", "name", "seq", order: "name")) + (try app.values("notes", "rowid", "body", "tag"))
        + (try app.texts("SELECT rowid FROM notes WHERE notes MATCH 'run'")) + (try app.texts("SELECT rowid FROM search WHERE search MATCH 'b'"))
        + (try app.values("old", "docid", "body")) + (try app.texts("SELECT docid FROM old WHERE old MATCH 'moon'")) + (try app.values("places", "id", "x0", "x1", "label"))
}

struct DumpFixture {
    let folder: Folder
    let path: String

    init(_ sql: String = .everything) throws {
        folder = try Folder()
        path = try makeFile(folder, sql)
    }

    var tuning: SQLiteSession.Tuning {
        var tuning = SQLiteSession.Tuning()
        tuning.patience = .milliseconds(200)
        tuning.temporaryFolder = folder.url
        return tuning
    }

    /// - Returns: The path of the copy.
    @discardableResult
    func dump(_ request: DumpRequest, of path: String? = nil, to name: String = "copy", progress: @escaping DumpProgressHandler = { _ in }) async throws -> (path: String, report: DumpReport) {
        let session = try await open(path ?? self.path, .agent(readOnly: true), tuning: tuning)
        let file = try makeOutput(folder, name)
        defer { try? file.close() }
        let writer = DumpWriter(file)
        let report = try await session.dump(request, to: writer, progress: progress)
        try writer.flush()
        await session.close()
        return (folder.path(name), report)
    }

    @discardableResult
    func restore(_ file: String, as format: DumpFormat, into target: String, options: RestoreOptions = .init(), purpose: SessionPurpose = .agent(readOnly: false),
                 progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        let session = try await open(target, purpose, tuning: tuning)
        let input = try FileDescriptor.open(file, .readOnly)
        defer { try? input.close() }
        let report = try await session.restore(DumpInspection(format: format, engine: .sqlite), from: try DumpReader(input), options: options, progress: progress)
        await session.close()
        return report
    }

    func empty(_ name: String = "target.db") throws -> String { try folder.write(Data(), to: name) }
    func text(_ path: String) throws -> String { String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self) }
}

@Suite struct DatabaseDumpTests {
    @Test func theCopyIsTheSameDatabase() async throws {
        let fixture = try DumpFixture()
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sqliteDatabase))
        #expect(try contents(copy) == contents(fixture.path))
        #expect(try OtherApp(copy).texts("PRAGMA user_version") == ["7"])
        #expect(try OtherApp(copy).texts("PRAGMA integrity_check") == ["ok"])
        let size = Int64(try Data(contentsOf: URL(filePath: copy)).count)
        #expect(report.objects == 9 && report.items == nil && report.bytes == size)
        #expect(report.warnings == ["Full-text indexes can keep the words of rows that were deleted, and the copy has them too: “notes”, “search” and “old”. An SQL file does not have them."])
        // Nothing of the private copy stays, and nothing next to the database.
        #expect(fixture.folder.names == ["copy", "shop.db"])
    }

    @Test func itHasNothingOfTheDeletedRows() async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE t (a); CREATE TABLE gone (a);
            INSERT INTO gone SELECT 'top secret words ' || i FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) SELECT i FROM n);
            DELETE FROM gone; INSERT INTO t VALUES ('stays');
            """)
        #expect(try fixture.text(fixture.path).contains("secret words"))
        #expect(!(try fixture.text(try await fixture.dump(DumpRequest(format: .sqliteDatabase)).path)).contains("secret words"))
    }

    @Test func copiesOnlyTheChosenTables() async throws {
        let fixture = try DumpFixture()
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sqliteDatabase, objects: [ObjectRef(name: "counted"), ObjectRef(name: "names", kind: .view), ObjectRef(name: "notes")]))
        #expect(try OtherApp(copy).texts("SELECT name FROM sqlite_schema WHERE name NOT GLOB 'notes_*' AND name NOT LIKE 'sqlite_%' ORDER BY name") == ["by_v", "counted", "logs", "names", "notes", "through"])
        #expect(try OtherApp(copy).values("counted", "id", "v") == ["1|'a'", "2|'b'"])
        #expect(report.objects == 3 && report.warnings.count == 2)
        // Not even in the free pages.
        let bytes = try fixture.text(copy)
        #expect(!bytes.contains("two\nlines") && !bytes.contains("hello moon"))
        await #expect(throws: DBError.self) { try await fixture.dump(DumpRequest(format: .sqliteDatabase, objects: [ObjectRef(name: "nope")])) }
        await #expect(throws: DBError.self) { try await fixture.dump(DumpRequest(format: .sqliteDatabase, objects: [])) }
        await #expect(throws: DBError.self) { try await fixture.dump(DumpRequest(format: .sqliteDatabase, objects: [ObjectRef(name: "sqlite_sequence")])) }
    }

    @Test func copiesOnlyTheStructure() async throws {
        let fixture = try DumpFixture()
        let copy = try await fixture.dump(DumpRequest(format: .sqliteDatabase, content: .structureOnly)).path, app = try OtherApp(copy)
        let names = "SELECT type || name FROM sqlite_schema WHERE name <> 'sqlite_stat1' ORDER BY name"
        #expect(try app.texts(names) == OtherApp(fixture.path).texts(names))
        for table in ["\"odd \"\"name\"", "compact", "counted", "log", "notes", "search", "old", "places", "sqlite_sequence", "notes_content"] {
            #expect(try app.texts("SELECT count(*) FROM \(table)") == ["0"], "\(table)")
        }
        #expect(!(try fixture.text(copy)).contains("running far"))
        #expect(await message { try await fixture.dump(DumpRequest(format: .sqliteDatabase, content: .dataOnly)) }
            == "A database file always has the structure of its tables. Copy only the data to an SQL file.")
    }

    /// The copy is of one instant, also of what is only in the log.
    @Test func copiesTheLogToo() async throws {
        let fixture = try DumpFixture()
        let other = try OtherApp(fixture.path, "PRAGMA journal_mode = WAL; INSERT INTO log (what) VALUES ('in the log'); BEGIN; INSERT INTO log (what) VALUES ('not yet')")
        let copy = try await fixture.dump(DumpRequest(format: .sqliteDatabase)).path
        #expect(try OtherApp(copy).values("log", "what") == ["'in the log'"])
        withExtendedLifetime(other) {}
    }

    @Test func neverWritesOverTheDatabase() async throws {
        let fixture = try DumpFixture(), before = try Data(contentsOf: URL(filePath: fixture.path))
        #expect(link(fixture.path, fixture.folder.path("link")) == 0)
        for name in ["shop.db", "link"] {
            for format in [DumpFormat.sqliteDatabase, .sql] {
                let session = try await open(fixture.path, .interactive(readOnly: true), tuning: fixture.tuning)
                let file = try FileDescriptor.open(fixture.folder.path(name), .readWrite)
                #expect(await message { _ = try await session.dump(DumpRequest(format: format), to: DumpWriter(file), progress: { _ in }) } == "The file is the database itself. Choose another one.")
                try file.close()
            }
        }
        #expect(try Data(contentsOf: URL(filePath: fixture.path)) == before)
    }

    @Test(arguments: [DumpFormat.sqliteDatabase, .sql]) func canBeCancelled(_ format: DumpFormat) async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE big (a); INSERT INTO big SELECT hex(randomblob(400)) FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200000) SELECT i FROM n);
            """)
        let session = try await open(fixture.path, .agent(readOnly: true), tuning: fixture.tuning), file = try makeOutput(fixture.folder, "copy")
        let isStarted = Atomic(false)
        let work = Task {
            try await session.dump(DumpRequest(format: format), to: DumpWriter(file), progress: { progress in
                let isWorking = progress.current == "big" || progress.current?.hasPrefix("Making") == true || progress.current?.hasPrefix("Writing") == true
                if isWorking { isStarted.store(true, ordering: .relaxed) }
            })
        }
        for _ in 0..<5_000 where !isStarted.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(2)) }
        work.cancel()
        await #expect(throws: DBError.cancelled) { try await work.value }
        #expect(fixture.folder.names == ["copy", "shop.db"])
        // Nothing holds the file.
        try OtherApp(fixture.path).run("PRAGMA busy_timeout = 0; BEGIN EXCLUSIVE; COMMIT")
        try file.close()
    }

    @Test func leavesTheTransactionOfTheUserAlone() async throws {
        let fixture = try DumpFixture(), session = try await open(fixture.path, tuning: fixture.tuning)
        _ = try await session.one("BEGIN; DELETE FROM counted WHERE id = 1")
        let file = try makeOutput(fixture.folder, "copy")
        #expect(await message { _ = try await session.dump(DumpRequest(format: .sql), to: DumpWriter(file), progress: { _ in }) }.hasPrefix("This session has an open transaction."))
        #expect(await message { _ = try await session.restore(DumpInspection(format: .sql), from: try DumpReader(file), options: RestoreOptions(), progress: { _ in }) }.hasPrefix("This session has an open transaction."))
        try file.close()
        #expect(try await session.value("SELECT count(*) FROM counted") == .int(1))
        _ = try await session.one("ROLLBACK")
        #expect(try await session.value("SELECT count(*) FROM counted") == .int(2))
    }

    @Test func refusesOtherFormats() async throws {
        let fixture = try DumpFixture()
        await #expect(throws: DBError.self) { try await fixture.dump(DumpRequest(format: .redisKeys)) }
        await #expect(throws: DBError.self) { try await fixture.restore(fixture.path, as: .mongoArchive, into: try fixture.empty()) }
    }
}

@Suite struct ScriptDumpTests {
    @Test func writesWhatSqlite3Writes() async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, v); INSERT INTO t (v) VALUES ('a'), (1.5), (X'0A'), (NULL);
            CREATE INDEX i ON t (v); CREATE VIEW w AS SELECT v FROM t -- no semicolon
            """)
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sql))
        let text = try fixture.text(copy)
        #expect(text == """
            PRAGMA foreign_keys=OFF;
            BEGIN TRANSACTION;
            CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, v);
            INSERT INTO "t" VALUES(1,'a');
            INSERT INTO "t" VALUES(2,1.5);
            INSERT INTO "t" VALUES(3,X'0A');
            INSERT INTO "t" VALUES(4,NULL);
            PRAGMA writable_schema=ON;
            CREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);
            DELETE FROM sqlite_sequence;
            INSERT INTO sqlite_sequence VALUES('t',4);
            PRAGMA writable_schema=OFF;
            CREATE VIEW w AS SELECT v FROM t -- no semicolon
            ;
            CREATE INDEX i ON t (v);
            COMMIT;

            """)
        #expect(report == DumpReport(objects: 2, items: 4, bytes: Int64(try fixture.text(copy).utf8.count)))
    }

    @Test func anotherSQLiteMakesTheSameDatabaseFromIt() async throws {
        let fixture = try DumpFixture()
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sql))
        let target = fixture.folder.path("target.db")
        _ = try OtherApp(target, try fixture.text(copy))
        #expect(try contents(target) == contents(fixture.path))
        #expect(report.warnings == ["The database has user_version = 7, which its app may use, and an SQL file does not keep it. A database file does."])
        #expect(report.items == 4 + 3 + 2 + 1 + 1 + 1)
        // What was deleted is in the index of the source, and not here.
        #expect(!(try fixture.text(copy)).contains("secret"))
    }

    @Test func choosesTablesAndContents() async throws {
        let fixture = try DumpFixture(), chosen = [ObjectRef(name: "counted"), ObjectRef(name: "names", kind: .view)]
        let some = try fixture.text(try await fixture.dump(DumpRequest(format: .sql, objects: chosen)).path)
        #expect(some.contains("CREATE TABLE counted") && some.contains("CREATE TRIGGER logs") && some.contains("CREATE VIEW names") && !some.contains("compact"))
        // The counters of the other tables of the target are not of this copy.
        #expect(some.contains("DELETE FROM sqlite_sequence WHERE name='counted';\nINSERT INTO sqlite_sequence VALUES('counted',3);") && !some.contains("DELETE FROM sqlite_sequence;"))
        let structure = try fixture.text(try await fixture.dump(DumpRequest(format: .sql, content: .structureOnly)).path)
        #expect(!structure.contains("INSERT INTO \"") && !structure.contains("sqlite_sequence") && structure.contains("CREATE VIRTUAL TABLE notes"))
        let (path, report) = try await fixture.dump(DumpRequest(format: .sql, objects: chosen, content: .dataOnly))
        #expect(!(try fixture.text(path)).replacing("CREATE TABLE IF NOT EXISTS sqlite_sequence", with: "").contains("CREATE"))
        #expect(report.warnings == ["Not in the copy, because a view has no data of its own: “names”."])
        await #expect(throws: DBError.self) { try await fixture.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "nope")])) }
    }

    @Test func theCopyIsOfOneInstant() async throws {
        let fixture = try DumpFixture("PRAGMA journal_mode = WAL; CREATE TABLE a (x); CREATE TABLE b (x); INSERT INTO a VALUES (1); INSERT INTO b VALUES (1);")
        let other = try OtherApp(fixture.path, "PRAGMA journal_mode = WAL")
        let failures = Mutex<[String]>([])
        let copy = try await fixture.dump(DumpRequest(format: .sql), progress: { progress in
            guard progress.current == "b" else { return }
            do { try OtherApp(fixture.path).run("INSERT INTO b VALUES (2)") } catch { failures.withLock { $0.append("\(error)") } }
        }).path
        #expect(failures.withLock { $0 } == [])
        let text = try fixture.text(copy)
        #expect(text.contains("INSERT INTO \"b\" VALUES(1);") && !text.contains("VALUES(2)"))
        withExtendedLifetime(other) {}
    }

    @Test func leavesOutWhatItDoesNotKnowAndSaysIt() async throws {
        let fixture = try DumpFixture("CREATE VIRTUAL TABLE empty USING fts5(a, content=''); INSERT INTO empty (rowid, a) VALUES (1, 'x'); CREATE VIRTUAL TABLE words USING fts5vocab(empty, 'row');")
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sql))
        #expect(report.warnings == ["“empty” is a full-text index that does not keep its text, so the copy has it empty."])
        #expect(try OtherApp(fixture.folder.path("target.db"), try fixture.text(copy)).texts("SELECT count(*) FROM words") == ["0"])
    }

    /// The text of a full-text index can come from a view, which has to be there before the index is made again.
    @Test func aFullTextIndexOfAViewIsRestored() async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE a (id INTEGER PRIMARY KEY, t TEXT); INSERT INTO a VALUES (3, 'red fox'), (8, 'blue whale');
            CREATE VIRTUAL TABLE f USING fts5(t, content='v', content_rowid='id'); CREATE VIEW v AS SELECT id, t FROM a; INSERT INTO f(f) VALUES ('rebuild');
            CREATE TRIGGER into_f AFTER INSERT ON a BEGIN INSERT INTO f (rowid, t) VALUES (new.id, new.t); END; ANALYZE;
            """)
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sql)), target = try fixture.empty()
        #expect(report.warnings == ["The statistics that make queries faster (ANALYZE) are not in an SQL file. After a restore, run ANALYZE."])
        try await fixture.restore(copy, as: .sql, into: target)
        #expect(try OtherApp(target).texts("SELECT rowid FROM f WHERE f MATCH 'whale'") == ["8"])
        #expect(try OtherApp(fixture.folder.path("other.db"), try fixture.text(copy)).texts("SELECT rowid FROM f WHERE f MATCH 'red'") == ["3"])

        // Without the view, only a database that has it can take the copy.
        let some = try await fixture.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "f")])).report
        #expect(some.warnings.contains { $0.contains("“f” is a full-text index of “v”, which is not in the copy") })
        let structure = try await fixture.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "f")], content: .structureOnly))
        #expect(!structure.report.warnings.contains { $0.contains("full-text") })
        #expect(!(try fixture.text(structure.path)).contains("rebuild"))
        // And nothing makes an index of what is not there.
        try OtherApp(fixture.path).run("DROP VIEW v")
        let orphan = try await fixture.dump(DumpRequest(format: .sql))
        #expect(orphan.report.warnings.contains { $0.contains("which the database does not have") })
        try await fixture.restore(orphan.path, as: .sql, into: try fixture.empty("orphan.db"))
    }

    /// Full-text indexes, and many apps, find the rows of a table by their number.
    @Test(arguments: [false, true]) func rowsKeepTheirNumbers(_ isRemote: Bool) async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE notes (title TEXT); INSERT INTO notes VALUES ('zero'), ('one'), ('two'), ('three'); DELETE FROM notes WHERE title = 'zero'; CREATE INDEX by_title ON notes (title);
            CREATE VIRTUAL TABLE f USING fts5(body); INSERT INTO f (rowid, body) SELECT rowid, title FROM notes;
            CREATE TABLE posts (id TEXT PRIMARY KEY, title, twice AS (title || title)); INSERT INTO posts (rowid, id, title) VALUES (-4, 'n', 1), (0, 'z', 2), (7, 'b', 3), (8, 'a', 4), (9223372036854775807, 'c', 5);
            CREATE TABLE odd (id INTEGER PRIMARY KEY DESC, v); INSERT INTO odd (rowid, id, v) VALUES (5, 1, 'x');
            CREATE TABLE plain (v); INSERT INTO plain VALUES ('b'), ('a'); CREATE INDEX by_v ON plain (v);
            CREATE TABLE named ("rowid", v); INSERT INTO named (_rowid_, "rowid", v) VALUES (6, 1, 2);
            CREATE TABLE keyed (id INTEGER PRIMARY KEY, description UNIQUE); INSERT INTO keyed VALUES (3, 'x'), (9, 'y');
            """)
        let copy: String
        if isRemote {
            let session = try await open(fixture.path, .agent(readOnly: true)), file = try makeOutput(fixture.folder, "remote"), writer = DumpWriter(file)
            var dumper = SQLiteScriptDumper(DumpRequest(format: .sql), from: RemoteDouble(session: session), to: writer, progress: { _ in })
            #expect(try await dumper.run().warnings.isEmpty)
            try writer.flush()
            try file.close()
            copy = fixture.folder.path("remote")
        } else {
            let result = try await fixture.dump(DumpRequest(format: .sql))
            #expect(result.report.warnings.isEmpty)
            copy = result.path
        }
        let text = try fixture.text(copy)
        // Only the ones that a new table would not give.
        #expect(text.contains("INSERT INTO \"notes\"(\"rowid\",\"title\") VALUES(2,'one');\nINSERT INTO \"notes\" VALUES('two');"))
        #expect(text.contains("INSERT INTO \"plain\" VALUES('b');\nINSERT INTO \"plain\" VALUES('a');"), "in the order of the table, and not of its index")
        let target = try fixture.empty()
        try await fixture.restore(copy, as: .sql, into: target)
        #expect(try OtherApp(target).texts("SELECT notes.title || '=' || f.body FROM f JOIN notes ON notes.rowid = f.rowid ORDER BY 1") == ["one=one", "three=three", "two=two"])
        for (table, number) in [("notes", "rowid"), ("posts", "rowid"), ("odd", "rowid"), ("plain", "rowid"), ("named", "_rowid_"), ("keyed", "rowid")] {
            let value = switch table { case "notes": "title"; case "posts": "id"; case "keyed": "description"; default: "v" }
            let query = "SELECT \(number) || '|' || \(value) FROM \(table) ORDER BY \(number)"
            #expect(try OtherApp(target).texts(query) == OtherApp(fixture.path).texts(query), "\(table)")
        }
        #expect(try OtherApp(target).texts("SELECT rowid || id FROM posts ORDER BY rowid") == ["-4n", "0z", "7b", "8a", "9223372036854775807c"])
    }

    /// In a table that already has rows, a number could be of another row.
    @Test func numbersThatCannotBeKeptAreTold() async throws {
        let fixture = try DumpFixture("""
            CREATE TABLE notes (title); INSERT INTO notes (rowid, title) VALUES (2, 'two'); CREATE TABLE whole (v); INSERT INTO whole VALUES (1), (2);
            CREATE TABLE hidden (rowid, oid, _rowid_); INSERT INTO hidden VALUES (1, 2, 3);
            """)
        let (copy, report) = try await fixture.dump(DumpRequest(format: .sql, content: .dataOnly))
        #expect(try fixture.text(copy).contains("INSERT INTO \"notes\" VALUES('two');"))
        #expect(report.warnings.contains { $0.hasPrefix("The rows of “notes” get other numbers") })
        #expect(report.warnings.contains { $0.contains("(rowid) of “hidden” are not in the copy") })
        #expect(try await fixture.dump(DumpRequest(format: .sql, content: .structureOnly)).report.warnings.isEmpty)
    }

    /// The schema of a file is text of somebody else. `sqlite3` would run what comes after the definition.
    @Test func aDefinitionCannotBringOtherStatements() async throws {
        let fixture = try DumpFixture("CREATE TABLE t (a); PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = 'CREATE TABLE t (a);' || char(10) || '.shell touch /tmp/owned' || char(10);")
        let session = try await open(fixture.path, .agent(readOnly: true))
        #expect(try await session.value("SELECT count(*) FROM t") == .int(0))
        #expect(await message { try await fixture.dump(DumpRequest(format: .sql)) }.contains("has more than one statement"))
    }

    /// D1 and Turso give the rows in pages and without their classes.
    @Test func aRemoteSourceGivesTheSameFile() async throws {
        let fixture = try DumpFixture()
        let session = try await open(fixture.path, .agent(readOnly: true)), local = try fixture.text(try await fixture.dump(DumpRequest(format: .sql)).path)
        for form in [SQLiteCatalog.PragmaForm.functions, .statements] {
            let file = try makeOutput(fixture.folder, "remote"), writer = DumpWriter(file)
            var dumper = SQLiteScriptDumper(DumpRequest(format: .sql), from: RemoteDouble(session: session), form: form, to: writer, progress: { _ in })
            let report = try await dumper.run()
            try writer.flush()
            try file.close()
            #expect(report.items == 12)
            let remote = try fixture.text(fixture.folder.path("remote"))
            // Each SQLite writes a number with its own digits, so what matters is what they make.
            _ = try OtherApp(fixture.folder.path("a-\(form).db"), remote)
            #expect(try contents(fixture.folder.path("a-\(form).db")) == contents(fixture.path))
            #expect(remote.count(where: \.isNewline) == local.count(where: \.isNewline))
        }
    }

    private struct RemoteDouble: SQLiteDumpSource {
        let session: SQLiteSession
        var rowsPerPage: Int { 2 }
        /// As JSON would.
        func read(_ statements: [String]) async throws -> [ResultSet] {
            try await session.read(statements).map { result in
                var result = result
                result.rows = result.rows.map { row in
                    row.map { value in
                        switch value {
                        case .int(let number): .double(Double(number))
                        case .bytes(let data): .text(String(decoding: data, as: UTF8.self))
                        default: value
                        }
                    }
                }
                return result
            }
        }
    }
}
