import DBCore
import Foundation
import Testing
@testable import DBSQLite

/// An SQL file that fills tables with triggers. Its rows already have what the triggers did when somebody wrote them.
@Suite struct TriggerRestoreTests {
    private static let schema = """
        CREATE TABLE audit (id INTEGER PRIMARY KEY, what); CREATE TABLE totals (id INTEGER PRIMARY KEY, n); CREATE TABLE items (id INTEGER PRIMARY KEY, name);
        CREATE VIRTUAL TABLE found USING fts5(name, content='items', content_rowid='id'); INSERT INTO totals VALUES (1, 0);
        CREATE TRIGGER counts AFTER INSERT ON items BEGIN
            UPDATE totals SET n = n + 1; INSERT INTO audit (what) VALUES ('new ' || new.name); INSERT INTO found (rowid, name) VALUES (new.id, new.name);
        END;
        CREATE TRIGGER forgets AFTER DELETE ON items BEGIN INSERT INTO found (found, rowid, name) VALUES ('delete', old.id, old.name); END;
        INSERT INTO items (name) VALUES ('one'), ('two');
        """

    private func state(_ path: String) throws -> [String] {
        let app = try OtherApp(path)
        return try app.values("totals", "id", "n") + app.values("audit", "id", "what") + app.values("items", "id", "name") + app.texts("SELECT rowid FROM found WHERE found MATCH 'one'")
    }

    @Test func aCopyOfTheRowsBringsThemBackAsTheyWere() async throws {
        let fixture = try DumpFixture(Self.schema), before = try state(fixture.path)
        let copy = try await fixture.dump(DumpRequest(format: .sql, content: .dataOnly)).path
        try OtherApp(fixture.path).run("INSERT INTO items (name) VALUES ('three'); DELETE FROM items WHERE id = 1")
        let report = try await fixture.restore(copy, as: .sql, into: fixture.path, options: RestoreOptions(replacesExisting: true))
        #expect(try state(fixture.path) == before)
        #expect(report.warnings.isEmpty)
        // They are on again for whoever comes next, also in the same session.
        try OtherApp(fixture.path).run("INSERT INTO items (name) VALUES ('four')")
        #expect(try OtherApp(fixture.path).texts("SELECT n FROM totals") == ["3"])
    }

    @Test func saysWhatIsLeftOutOfDate() async throws {
        let fixture = try DumpFixture(Self.schema)
        let copy = try await fixture.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "items"), ObjectRef(name: "audit")], content: .dataOnly)).path
        let report = try await fixture.restore(copy, as: .sql, into: fixture.path, options: RestoreOptions(replacesExisting: true))
        #expect(report.warnings == ["The triggers of “items” did not run, because the rows of a copy already have what they did. They also write in tables that are not in the file, "
            + "which may not match the restored rows: “found” and “totals”."])
        #expect(try OtherApp(fixture.path).texts("SELECT n FROM totals") == ["2"])
    }

    /// Without its triggers, SQLite cannot put rows in a view. And whoever writes a trigger before the rows counts on it.
    @Test func aFileThatNeedsTriggersHasThem() async throws {
        let fixture = try DumpFixture(Self.schema + "CREATE VIEW names AS SELECT name FROM items; CREATE TRIGGER through INSTEAD OF INSERT ON names BEGIN INSERT INTO items (name) VALUES (new.name); END;")
        let file = try fixture.folder.write(Data("""
            INSERT INTO items (name) VALUES ('quiet');
            INSERT INTO names VALUES ('loud');
            INSERT INTO items (name) VALUES ('quiet again');
            CREATE TABLE log (a);
            CREATE TRIGGER logs AFTER INSERT ON items BEGIN INSERT INTO log VALUES (new.name); END;
            INSERT INTO items (name) VALUES ('last');
            """.utf8), to: "file.sql")
        try await fixture.restore(file, as: .sql, into: fixture.path)
        let app = try OtherApp(fixture.path)
        #expect(try app.texts("SELECT what FROM audit") == ["new one", "new two", "new loud", "new last"])
        #expect(try app.texts("SELECT a FROM log") == ["last"])
        #expect(try app.texts("SELECT count(*) FROM items") == ["6"])
    }

    @Test(arguments: [
        ("CREATE TRIGGER a AFTER INSERT ON t BEGIN SELECT 1; END", SQLiteTrigger.Event.insert), ("create temp trigger if not exists \"insert\" before delete on t begin select 1; end", .delete),
        ("CREATE TRIGGER main.[a b] INSTEAD OF UPDATE OF insert_at ON t BEGIN SELECT 1; END", .update), ("CREATE TRIGGER 'x' INSERT ON t BEGIN SELECT 1; END", .insert),
        ("CREATE TRIGGER a /* DELETE */ INSERT ON t BEGIN SELECT 1; END", .insert), ("CREATE TRIGGER", nil), ("", nil), ("CREATE TRIGGER \"a", nil),
    ]) func readsWhatATriggerIsFor(_ sql: String, _ event: SQLiteTrigger.Event?) throws {
        #expect(try #require(SQLiteTrigger([.text("a"), .text("t"), .text(sql)])).event == event)
        #expect(SQLiteTrigger([.text("a"), .null, .text(sql)]) == nil && SQLiteTrigger([]) == nil)
    }
}

/// FTS4 can have a language for each row, in a column that `SELECT *` does not show.
@Suite struct LanguageDumpTests {
    @Test func keepsTheLanguageOfEachRow() async throws {
        let fixture = try DumpFixture("""
            CREATE VIRTUAL TABLE f4 USING fts4(t, languageid="lid"); INSERT INTO f4 (docid, t, lid) VALUES (1, 'hola mundo', 5), (4, 'hello world', 0);
            CREATE VIRTUAL TABLE plain USING fts4(t); INSERT INTO plain (t) VALUES ('hola');
            """)
        let copy = try await fixture.dump(DumpRequest(format: .sql)), target = try fixture.empty()
        #expect(copy.report.warnings.isEmpty)
        #expect(try fixture.text(copy.path).contains("INSERT INTO \"f4\"(\"rowid\",\"t\",\"lid\") VALUES(1,'hola mundo',5);"))
        try await fixture.restore(copy.path, as: .sql, into: target)
        for path in [fixture.path, target] {
            let app = try OtherApp(path)
            #expect(try app.values("f4", "docid", "t", "lid") == ["1|'hola mundo'|5", "4|'hello world'|0"])
            #expect(try app.texts("SELECT docid FROM f4 WHERE f4 MATCH 'mundo' AND lid = 5") == ["1"])
        }
    }

    @Test func saysWhatOnlyADatabaseFileKeeps() async throws {
        let fixture = try DumpFixture("CREATE VIRTUAL TABLE f USING fts5(a, locale=1); INSERT INTO f VALUES (fts5_locale('es', 'hola'))")
        let warnings = try await fixture.dump(DumpRequest(format: .sql)).report.warnings
        #expect(warnings == ["“f” can keep the language of each text (locale=1), which an SQL file does not have. A database file does."])
    }
}
