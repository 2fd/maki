import DBCore
import Foundation
import Testing
@testable import DBSQLite

@Suite struct CatalogTests {
    let folder: Folder
    init() throws { folder = try Folder() }

    private func structure(_ sql: String, of name: String, kind: ObjectKind = .table) async throws -> ObjectStructure {
        try await open(try makeFile(folder, sql), .agent(readOnly: true)).describe(ObjectRef(name: name, kind: kind))
    }

    @Test func listsWhatTheUserMade() async throws {
        let path = try makeFile(folder, .shop + """
            CREATE VIRTUAL TABLE notes USING fts5(body);
            CREATE TABLE "weird ""name" (a); CREATE TABLE compact (a PRIMARY KEY) WITHOUT ROWID; CREATE TABLE strictly (a INTEGER) STRICT;
            CREATE VIEW broken AS SELECT * FROM missing;
            INSERT INTO "weird ""name" VALUES (1); ANALYZE;
            """)
        let objects = try await open(path, .agent(readOnly: true)).listObjects(schema: nil)
        #expect(objects.map(\.ref.name) == ["broken", "compact", "customers", "notes", "orders", "spent", "strictly", "weird \"name"])
        #expect(objects.filter { $0.ref.kind == .view }.map(\.ref.name) == ["broken", "spent"])
        #expect(objects.compactMap(\.comment) == ["Virtual table (fts5)"])
        #expect(objects.first { $0.ref.name == "orders" }?.estimatedRows == 3)
        #expect(objects.allSatisfy { $0.ref.schema == nil })
    }

    /// Both forms give the same, for the servers that only take one of them.
    @Test func thePragmaFormsAgree() async throws {
        let session = try await open(try makeFile(folder, .shop + "CREATE TABLE loose (a, b UNIQUE);"))
        let functions = SQLiteCatalog(session, pragmas: .functions), statements = SQLiteCatalog(session, pragmas: .statements)
        let objects = try await functions.objects()
        #expect(try await statements.objects() == objects)
        for object in objects { #expect(try await statements.structure(of: object.ref) == functions.structure(of: object.ref)) }
        let hidden = SQLiteCatalog(session) { $0.hasPrefix("cust") }
        #expect(try await hidden.objects().map(\.ref.name) == ["loose", "orders", "spent"])
    }

    @Test func describesColumns() async throws {
        let table = try await structure("""
            CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x', price DECIMAL(10,2) DEFAULT (1 + 1),
                double REAL GENERATED ALWAYS AS (price * 2), kept TEXT AS (upper(name)) STORED, anything);
            """, of: "T")
        #expect(table.ref == ObjectRef(name: "t"))
        #expect(table.columns.map(\.name) == ["id", "name", "price", "double", "kept", "anything"])
        #expect(table.columns.map(\.typeName) == ["INTEGER", "TEXT", "DECIMAL(10,2)", "REAL", "TEXT", ""])
        #expect(table.columns.map(\.isNullable) == [false, false, true, true, true, true])
        #expect(table.columns.map(\.defaultValue) == [nil, "'x'", "1 + 1", nil, nil, nil])
        #expect(table.columns.map(\.isGenerated) == [true, false, false, true, true, false])
        #expect(table.identityColumns == ["id"])
    }

    @Test(arguments: [
        ("CREATE TABLE t (a TEXT PRIMARY KEY, b)", ["a"], true), ("CREATE TABLE t (a TEXT PRIMARY KEY NOT NULL, b)", ["a"], false),
        ("CREATE TABLE t (a TEXT PRIMARY KEY, b) WITHOUT ROWID", ["a"], false), ("CREATE TABLE t (a TEXT PRIMARY KEY, b TEXT) STRICT", ["a"], false),
        // Not the rowid: a mistake of old versions that stays for their files.
        ("CREATE TABLE t (a INTEGER PRIMARY KEY DESC, b)", ["a"], true), ("CREATE TABLE t (a INT PRIMARY KEY, b)", ["a"], true),
        ("CREATE TABLE t (a, b, PRIMARY KEY (b, a))", ["a", "b"], true), ("CREATE TABLE t (a UNIQUE NOT NULL, b)", ["a"], false),
    ]) func knowsWhatIdentifiesARow(_ sql: String, _ identity: [String], _ isNullable: Bool) async throws {
        let table = try await structure(sql, of: "t")
        #expect(table.identityColumns == identity)
        #expect(table.columns.first { $0.name == identity[0] }?.isNullable == isNullable)
        #expect(table.columns.count == 2)
    }

    /// The number of the row is what identifies it when nothing else does.
    @Test(arguments: [
        ("CREATE TABLE t (a, b)", "rowid"), ("CREATE TABLE t (a UNIQUE, b)", "rowid"), ("CREATE TABLE t (rowid, b)", "_rowid_"), ("CREATE TABLE t (RowID, _ROWID_)", "oid"),
        ("CREATE TABLE t (a NOT NULL, b); CREATE UNIQUE INDEX i ON t (a) WHERE b > 1", "rowid"), ("CREATE TABLE t (a NOT NULL, b); CREATE UNIQUE INDEX i ON t (abs(a))", "rowid"),
    ]) func aTableWithoutAKeyHasNumbers(_ sql: String, _ name: String) async throws {
        let session = try await open(try makeFile(folder, sql))
        let table = try await session.describe(ObjectRef(name: "t"))
        #expect(table.identityColumns == [name] && table.columns.count == 3 && table.columns[0].isGenerated && !table.columns[0].isNullable)
        #expect(try await session.catalog.columns(of: ObjectRef(name: "t")) == table.columns)
    }

    @Test func aTableThatHidesItsNumbersCannotBeEdited() async throws {
        #expect(try await structure("CREATE TABLE t (rowid, _rowid_, oid)", of: "t").identityColumns.isEmpty)
        #expect(try await structure("CREATE VIEW v AS SELECT 1 AS a", of: "v", kind: .view).identityColumns.isEmpty)
    }

    @Test func describesIndexesAndKeys() async throws {
        let table = try await structure("""
            CREATE TABLE parents (a, b, PRIMARY KEY (b, a)); CREATE TABLE others (x UNIQUE);
            CREATE TABLE t (id INTEGER PRIMARY KEY, a, b, c UNIQUE, FOREIGN KEY (a, b) REFERENCES parents ON DELETE CASCADE, FOREIGN KEY (c) REFERENCES others (x) ON UPDATE SET NULL);
            CREATE INDEX plain ON t (a, b DESC);
            CREATE UNIQUE INDEX partial ON t (lower(b) COLLATE NOCASE DESC, a + 1) WHERE c IS NOT NULL AND b <> 'x''y'; -- why
            """, of: "t")
        let indexes = Dictionary(uniqueKeysWithValues: table.indexes.map { ($0.name, $0) })
        #expect(indexes["plain"] == IndexInfo(name: "plain", columns: ["a", "b"]))
        #expect(indexes["partial"] == IndexInfo(name: "partial", columns: ["lower(b)", "a + 1"], isUnique: true, predicate: "c IS NOT NULL AND b <> 'x''y'"))
        #expect(indexes["sqlite_autoindex_t_1"] == IndexInfo(name: "sqlite_autoindex_t_1", columns: ["c"], isUnique: true))
        #expect(table.foreignKeys == [
            ForeignKeyInfo(name: "Foreign key 1", columns: ["a", "b"], target: ObjectRef(name: "parents"), targetColumns: ["b", "a"], onUpdate: "NO ACTION", onDelete: "CASCADE"),
            ForeignKeyInfo(name: "Foreign key 2", columns: ["c"], target: ObjectRef(name: "others"), targetColumns: ["x"], onUpdate: "SET NULL", onDelete: "NO ACTION"),
        ])
    }

    @Test func theDDLHasEverythingOfTheTable() async throws {
        let sql = ["CREATE TABLE t (a INTEGER PRIMARY KEY, b -- the last one\n)", "CREATE INDEX i ON t (b)", "CREATE TRIGGER g AFTER INSERT ON t BEGIN UPDATE t SET b = 1; END"]
        let table = try await structure(sql.joined(separator: ";") + ";", of: "t")
        #expect(table.ddl == "\(sql[0])\n;\n\n\(sql[1]);\n\n\(sql[2]);")
    }

    @Test func readsTheTablesOfTheSchemaToo() async throws {
        let session = try await open(try makeFile(folder, .shop + "CREATE VIRTUAL TABLE notes USING fts5(body, tag);"), .agent(readOnly: true))
        #expect(try await session.describe(ObjectRef(name: "sqlite_schema")).columns.map(\.name) == ["type", "name", "tbl_name", "rootpage", "sql"])
        #expect(try await session.describe(ObjectRef(name: "notes")).columns.map(\.name) == ["body", "tag"])
        #expect(await message { _ = try await session.describe(ObjectRef(name: "nope")) } == "There is no table or view “nope” in this database. (SQLITE_ERROR)")
    }

    /// Text of somebody else in every place where a name goes.
    @Test(arguments: ["'); DROP TABLE t; --", "a\"b'c`d]e", "", " ", "🙂", "select"]) func namesCannotGetOutOfTheirQuotes(_ name: String) async throws {
        let quoted = "\"\(name.replacing("\"", with: "\"\""))\""
        let path = try makeFile(folder, "CREATE TABLE \(quoted) (\(quoted) PRIMARY KEY, b REFERENCES \(quoted)); INSERT INTO \(quoted) VALUES (1, 1); CREATE INDEX \"i\(quoted.dropFirst()) ON \(quoted) (b);")
        let session = try await open(path), ref = ObjectRef(name: name)
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == [name])
        let table = try await session.describe(ref)
        #expect(table.columns.map(\.name) == [name, "b"] && table.indexes.count == 2 && table.foreignKeys[0].target == ref && table.foreignKeys[0].targetColumns == [name])
        #expect(try await session.browse(BrowseRequest(object: ref)).rows == [[.int(1), .int(1)]])
        #expect(try await session.count(ref, filter: .none) == RowCount(value: 1, isEstimate: false))
        try await session.apply(ChangeSet(object: ref, columns: table.columns, changes: [.update(identity: [name: .int(1)], values: ["b": .null])]))
        #expect(try await session.browse(BrowseRequest(object: ref)).rows == [[.int(1), .null]])
    }
}

@Suite struct RowTests {
    let folder: Folder
    let path: String
    let customers = ObjectRef(name: "customers")
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    private func changes(_ session: SQLiteSession, _ table: String, _ changes: [RowChange]) async throws -> ChangeSet {
        let ref = ObjectRef(name: table)
        return ChangeSet(object: ref, columns: try await session.describe(ref).columns, changes: changes)
    }

    @Test func browsesInOrderAndInPages() async throws {
        let session = try await open(path, .interactive(readOnly: true))
        let page = try await session.browse(BrowseRequest(object: customers, sort: [SortOrder(column: "name", ascending: false)], offset: 1, limit: 1))
        #expect(page.rows == [[.int(2), .text("Bob"), .text("bob@example.com"), .text("x")]])
        #expect(page.columns.map(\.name) == ["id", "name", "email", "notes"])
        let view = try await session.browse(BrowseRequest(object: ObjectRef(name: "spent", kind: .view), sort: [SortOrder(column: "name")]))
        #expect(view.rows == [[.text("Ada"), .double(29.5)], [.text("Bob"), .double(0.1)]])
    }

    @Test func filters() async throws {
        let session = try await open(path)
        func names(_ filter: RowFilter) async throws -> [String] {
            let count = try await session.count(customers, filter: filter)
            let rows = try await session.browse(BrowseRequest(object: customers, filter: filter)).rows
            #expect(count == RowCount(value: rows.count, isEstimate: false))
            return rows.compactMap { $0[1].displayText }
        }
        #expect(try await names(.conditions([FilterCondition(column: "id", op: .greaterThan, value: "1")], matchAll: true)) == ["Bob", "Eve"])
        #expect(try await names(.conditions([FilterCondition(column: "name", op: .contains, value: "a")], matchAll: true)) == ["Ada"])
        #expect(try await names(.conditions([FilterCondition(column: "notes", op: .isNull)], matchAll: true)) == ["Ada"])
        #expect(try await names(.raw("length(name) = 3 AND notes = 'x'")) == ["Bob"])
        await #expect(throws: DBError.self) { try await session.browse(BrowseRequest(object: customers, filter: .raw("1); DELETE FROM customers; --"))) }
        #expect(try await session.count(customers, filter: .none).value == 3)
    }

    /// A count that never ends is not worth more than its limit. The last number of a row is close.
    @Test func estimatesALargeTable() async throws {
        var tuning = SQLiteSession.Tuning()
        tuning.countLimit = .zero
        let session = try await open(path, tuning: tuning)
        await #expect(throws: DBError.self) { try await session.count(customers, filter: .none) }
        tuning.countLimit = .milliseconds(100)
        try OtherApp(path).run("INSERT INTO customers (id, name) SELECT i + 10, 'x' FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) SELECT i FROM n)")
        #expect(try await open(path, tuning: tuning).count(customers, filter: .none) == RowCount(value: 1003, isEstimate: false))
    }

    // MARK: Changes (DAT-4, DAT-5)

    @Test func savesChangesInOneTransaction() async throws {
        let session = try await open(path)
        let set = try await changes(session, "customers", [
            .insert(values: ["name": .text("Zoe"), "notes": .bytes(Data([1, 2]))]), .update(identity: ["id": .int(1)], values: ["name": .text("Ada's"), "notes": .double(1)]),
            .delete(identity: ["id": .int(2)]),
        ])
        #expect(try await session.preview(set).count == 3)
        try await session.apply(set)
        #expect(try OtherApp(path).values("customers", "id", "name", "notes") == ["1|'Ada''s'|1.0", "3|'Eve'|4", "4|'Zoe'|X'0102'"])
        // The orders of the customer went with it.
        #expect(try OtherApp(path).texts("SELECT count(*) FROM orders") == ["2"])
    }

    @Test func aChangeThatIsNotOfOneRowUndoesEverything() async throws {
        let session = try await open(path)
        let set = try await changes(session, "customers", [.delete(identity: ["id": .int(1)]), .update(identity: ["id": .int(99)], values: ["name": .text("x")])])
        #expect(await message { try await session.apply(set) } == "Change 2 of 2 matched 0 rows instead of one: the row changed or was deleted meanwhile.")
        do {
            try await session.apply(try await changes(session, "customers", [.insert(values: ["name": .text("x")]), .insert(values: ["name": .null])]))
            Issue.record("nothing failed")
        } catch DBError.server(let error) {
            #expect(error.detail == "Change 2 of 2" && error.code == "SQLITE_CONSTRAINT_NOTNULL")
        }
        #expect(try OtherApp(path).texts("SELECT count(*) FROM customers") == ["3"])
        try OtherApp(path).run("PRAGMA busy_timeout = 0; BEGIN IMMEDIATE; COMMIT")
    }

    /// A trigger that changes other rows is not a change of the user.
    @Test func countsOnlyItsOwnRow() async throws {
        try OtherApp(path).run("CREATE TRIGGER t AFTER UPDATE ON customers BEGIN UPDATE orders SET total = total + 1; END")
        let session = try await open(path)
        try await session.apply(try await changes(session, "customers", [.update(identity: ["id": .int(1)], values: ["name": .text("x")])]))
        #expect(try OtherApp(path).values("orders", "total") == ["10.5", "21.0", "1.1"])
    }

    @Test func doesNotSaveInTheTransactionOfTheUser() async throws {
        let session = try await open(path)
        _ = try await session.one("BEGIN; DELETE FROM orders")
        let set = try await changes(session, "customers", [.delete(identity: ["id": .int(1)])])
        #expect(await message { try await session.apply(set) }.hasPrefix("This session has an open transaction."))
        _ = try await session.one("ROLLBACK")
        #expect(try OtherApp(path).texts("SELECT count(*) FROM orders") == ["3"])
        for purpose in [SessionPurpose.interactive(readOnly: true), .agent(readOnly: true)] {
            let reader = try await open(path, purpose)
            await #expect(throws: DBError.unsupported("This session is read-only.")) { try await reader.apply(set) }
        }
    }

    @Test func savesNothingWhileAnotherAppHasTheFile() async throws {
        let session = try await open(path, tuning: .init(patience: .milliseconds(50))), other = try OtherApp(path)
        let set = try await changes(session, "customers", [.delete(identity: ["id": .int(1)])])
        // A reader lets the changes start, but not end.
        try other.run("BEGIN; SELECT * FROM customers")
        #expect(await message { try await session.apply(set) }.hasPrefix("The file is in use by another app"))
        try other.run("COMMIT")
        #expect(try other.texts("SELECT count(*) FROM customers") == ["3"])
        try await session.apply(set)
        #expect(try other.texts("SELECT count(*) FROM customers") == ["2"])
    }

    @Test func editsRowsByTheirNumberWhileItIsTheSame() async throws {
        try OtherApp(path).run("CREATE TABLE loose (a, b); INSERT INTO loose VALUES (1, 'x'), (1, 'x'), (1, 'x'); DELETE FROM loose WHERE rowid = 1")
        let session = try await open(path), loose = ObjectRef(name: "loose")
        let page = try await session.browse(BrowseRequest(object: loose))
        #expect(page.columns.map(\.name) == ["rowid", "a", "b"] && page.rows.map(\.[0]) == [.int(2), .int(3)])
        try await session.apply(try await changes(session, "loose", [.update(identity: ["rowid": .int(3)], values: ["b": .text("y")]), .insert(values: ["a": .int(5)])]))
        #expect(try OtherApp(path).values("loose", "rowid", "a", "b") == ["2|1|'x'", "3|1|'y'", "4|5|NULL"])

        // Now the row 3 can be another one.
        try OtherApp(path).run("VACUUM")
        let set = try await changes(session, "loose", [.delete(identity: ["rowid": .int(3)])])
        #expect(await message { try await session.apply(set) } == "The database changed since the rows were read, and SQLite may have numbered them again. Reload the table before saving.")
        _ = try await session.browse(BrowseRequest(object: loose))
        try await session.apply(set)
    }
}
