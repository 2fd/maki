import DBCore
import DBNet
import Foundation
import Testing
@testable import DBRemoteSQLite

@Suite(.timeLimit(.minutes(1))) struct D1DumpTests {
    // MARK: Copies

    @Test func theCopyIsTheSameDatabase() async throws {
        let d1 = try await FakeD1(.everything), session = try await d1.connect(.agent(readOnly: true), token: FakeD1.reader), file = try DumpFixture()
        let report = try await file.dump(session)
        #expect(report.warnings == [])
        #expect(report.items == 11)
        #expect(report.objects == 6)
        let copy = try RealSQLite(dump: try file.text)
        #expect(try copy.contents() == d1.engine.contents())
        #expect(try copy.texts("SELECT name || seq FROM sqlite_sequence") == ["counted3"])
        #expect(try copy.texts("SELECT rowid FROM notes WHERE notes MATCH 'running'") == ["5"])
        #expect(!(try file.text.contains("_cf_KV")))
    }

    @Test func copiesTheChosenTables() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(.agent(readOnly: true)), file = try DumpFixture()
        let report = try await file.dump(session, objects: ["orders"], content: .dataOnly)
        #expect(try file.text.contains("INSERT INTO \"orders\" VALUES(1,1,9.5);") && !file.text.contains("CREATE TABLE orders") && report.items == 3)
        #expect(await failure { _ = try await file.dump(session, objects: ["_cf_KV"]) } != nil)
    }

    @Test func readsLongTablesInPages() async throws {
        let d1 = try await FakeD1("CREATE TABLE t (a TEXT, b); INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) SELECT 'row ' || i, i FROM n")
        let file = try DumpFixture(), report = try await file.dump(try await d1.connect(.agent(readOnly: true)))
        #expect(report.items == 3000 && report.warnings == [])
        #expect(try RealSQLite(dump: try file.text).contents() == d1.engine.contents())
        #expect(d1.statements.joined().filter { $0.sql.contains("ORDER BY") }.count > 2)
    }

    @Test func asksForLessWhenTheAnswerIsTooLarge() async throws {
        let d1 = try await FakeD1("CREATE TABLE t (id INTEGER PRIMARY KEY, a); INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40) SELECT i, zeroblob(10000) FROM n",
                                  rules: .init(largestResult: 100_000))
        let file = try DumpFixture(), report = try await file.dump(try await d1.connect())
        #expect(report.items == 40)
        #expect(try RealSQLite(dump: try file.text).contents() == d1.engine.contents())
    }

    @Test func aLargeValueIsWhole() async throws {
        let d1 = try await FakeD1("CREATE TABLE t (a, b); INSERT INTO t VALUES (randomblob(1500000), hex(randomblob(900000)))")
        let file = try DumpFixture()
        _ = try await file.dump(try await d1.connect())
        let copy = try RealSQLite(dump: try file.text)
        #expect(try copy.texts("SELECT a FROM t") == d1.engine.texts("SELECT a FROM t"))
        #expect(try copy.texts("SELECT b FROM t") == d1.engine.texts("SELECT b FROM t"))
    }

    @Test func textThatIsNotUTF8KeepsItsBytes() async throws {
        let d1 = try await FakeD1("CREATE TABLE t (a); INSERT INTO t VALUES ('fine'), (CAST(X'61FF62' AS TEXT)), ('\u{FFFD}')"), file = try DumpFixture()
        _ = try await file.dump(try await d1.connect())
        #expect(try RealSQLite(dump: try file.text).contents() == d1.engine.contents())
    }

    @Test func saysWhenTheDatabaseChangedMeanwhile() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(), file = try DumpFixture()
        let report = try await file.dump(session) { progress in if progress.current == "orders", progress.completedObjects == 1 { try? d1.engine.script("DELETE FROM orders WHERE id = 1") } }
        #expect(report.warnings.count == 1 && report.warnings[0].contains("may not be of a single moment"))
    }

    @Test func aTableWithTooManyColumnsIsAnError() async throws {
        let d1 = try await FakeD1("CREATE TABLE wide (\((1...100).map { "c\($0)" }.joined(separator: ", ")))"), file = try DumpFixture()
        #expect(await failure { _ = try await file.dump(try await d1.connect()) }?.localizedDescription.contains("100 columns") == true)
    }

    @Test func leavesRoomForTheUser() async throws {
        let d1 = try await FakeD1(rules: .init(headers: ["Ratelimit": "\"default\";r=20;t=1"])), session = try await d1.connect(), start = ContinuousClock.now
        _ = try await DumpFixture().dump(session)
        #expect(start.duration(to: .now) > .seconds(1))
    }

    // MARK: Restores

    @Test func whatIsRestoredIsTheSameDatabase() async throws {
        let source = try await FakeD1(.everything), target = try await FakeD1(""), file = try DumpFixture()
        _ = try await file.dump(try await source.connect())
        let report = try await file.restore(try await target.connect())
        #expect(try target.engine.contents() == source.engine.contents())
        #expect(report.objects == 6 && report.warnings == [])
        #expect(try target.engine.texts("SELECT name || seq FROM sqlite_sequence") == ["counted3"])
        // The token of the API stays with the API, and the address of the storage is not for anybody.
        let upload = try #require(target.server.requests.first { $0.method == "PUT" })
        #expect(upload.headers["authorization"] == nil && upload.headers["content-length"] == "\(upload.body.count)")
        #expect(String(decoding: upload.body, as: UTF8.self).hasPrefix("PRAGMA defer_foreign_keys = TRUE;\n"))
    }

    @Test func whatFindsRowsByNumberStillFindsThem() async throws {
        let source = try await FakeD1(.searchable), file = try DumpFixture()
        #expect(try await file.dump(try await source.connect(.agent(readOnly: true))).warnings == [])
        let d1 = try await FakeD1("")
        _ = try await file.restore(try await d1.connect())
        #expect(try d1.engine.texts(.foundByNumber) == ["4b", "9a", "g3", "three=three", "two=two"])
        // The number is the key of the page, so it takes no column more.
        let wide = try await FakeD1("CREATE TABLE wide (\((1...99).map { "c\($0)" }.joined(separator: ", "))); INSERT INTO wide (rowid, c1) VALUES (3, 'x')"), copy = try DumpFixture()
        #expect(try await copy.dump(try await wide.connect()).items == 1)
        #expect(try RealSQLite(dump: try copy.text).texts("SELECT rowid || c1 FROM wide") == ["3x"])
    }

    @Test func aLongValueGoesInParts() async throws {
        let text = String(repeating: "it's; -- é\n", count: 30_000), target = try await FakeD1("")
        let source = try RealSQLite("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT CHECK (length(CAST(a AS BLOB)) > 1000), b BLOB, c); INSERT INTO t VALUES (1, '\(text.replacing("'", with: "''"))', randomblob(500000), 7)")
        let blob = try source.texts("SELECT hex(b) FROM t")[0]
        let file = try DumpFixture("BEGIN; CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT CHECK (length(CAST(a AS BLOB)) > 1000), b BLOB, c);\nINSERT INTO t VALUES(1,'\(text.replacing("'", with: "''"))',X'\(blob)',7);\nINSERT INTO t VALUES(2,CAST(X'\(blob)' AS TEXT),NULL,8); COMMIT;")
        _ = try await file.restore(try await target.connect())
        #expect(try target.engine.texts("SELECT hex(b) FROM t WHERE id = 1") == [blob])
        #expect(try target.engine.texts("SELECT typeof(a) || typeof(b) || c FROM t") == ["textblob7", "textnull8"])
        #expect(try target.engine.texts("SELECT a FROM t WHERE id = 1") == [text])
        #expect(try target.engine.texts("SELECT hex(a) FROM t WHERE id = 2") == [blob])
        #expect(try target.engine.texts("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'maki%'") == ["0"])
    }

    @Test func aLongStatementWithoutLongValuesIsRefused() async throws {
        let target = try await FakeD1(""), file = try DumpFixture("CREATE TABLE t (a);\nINSERT INTO t VALUES \((0..<20_000).map { "(\($0))" }.joined(separator: ","));")
        let error = await failure { _ = try await file.restore(try await target.connect()) }
        #expect(error?.localizedDescription.hasPrefix("Line 2: This statement has") == true && error?.localizedDescription.hasSuffix("Nothing was changed.") == true)
        #expect(!target.server.requests.contains { $0.method == "PUT" })
    }

    @Test func replacesWhatExists() async throws {
        let target = try await FakeD1(), session = try await target.connect(), file = try DumpFixture()
        _ = try await file.dump(session)
        let before = try target.engine.contents()
        try target.engine.script("DELETE FROM orders; UPDATE customers SET name = 'x'; DROP VIEW spent; CREATE VIEW spent AS SELECT 1; DROP INDEX orders_by_customer")
        #expect(await failure { _ = try await file.restore(session) } != nil)
        _ = try await file.restore(session, replacing: true)
        #expect(try target.engine.contents() == before)
    }

    @Test func doesNotReachTheTablesThatAreNotInTheFile() async throws {
        let target = try await FakeD1(), session = try await target.connect(), before = try target.engine.contents()
        let file = try DumpFixture("CREATE TABLE customers (id INTEGER PRIMARY KEY, name); INSERT INTO customers VALUES (1, 'x');")
        #expect(await failure { _ = try await file.restore(session, replacing: true) }?.localizedDescription.contains("“orders” is not in the file and points to “customers”") == true)
        #expect(try target.engine.contents() == before)
        let rows = try DumpFixture("INSERT INTO orders VALUES (9, 1, 5);")
        _ = try await rows.restore(session, replacing: true)
        #expect(try target.engine.texts("SELECT id FROM orders") == ["9"])
    }

    @Test func aFailureLeavesTheDatabaseAsItWas() async throws {
        let target = try await FakeD1(), before = try target.engine.contents()
        let file = try DumpFixture("CREATE TABLE a (x); INSERT INTO a VALUES (1); INSERT INTO customers (id, name) VALUES (1, 'x');")
        guard case .server(let error) = await failure({ _ = try await file.restore(try await target.connect()) }) else { Issue.record("no error"); return }
        #expect(error.message.contains("UNIQUE") && error.message.contains("undoes"))
        #expect(try target.engine.contents() == before)
    }

    @Test func theFileOnlyGoesToTheStorageOfCloudflare() async throws {
        let target = try await FakeD1("", rules: .init(uploadHost: "https://example.com")), file = try DumpFixture("CREATE TABLE a (x);")
        let error = await failure { _ = try await file.restore(try await target.connect()) }
        #expect(error?.localizedDescription.contains("is not an address of this service") == true && error?.localizedDescription.contains("signed-secret") == false)
        #expect(!(try target.engine.contents()).contains { $0.contains("TABLE a") })
    }

    @Test func anImportThatD1ForgotIsChecked() async throws {
        let target = try await FakeD1("", rules: .init(forgetsImports: true)), session = try await target.connect()
        #expect(try await DumpFixture("CREATE TABLE a (x);").restore(session).objects == 1)
        guard case .outcomeUnknown(let message) = await failure({ _ = try await DumpFixture("CREATE TABLE a (x); CREATE TABLE b (y);").restore(session) }) else { Issue.record("it must be unknown"); return }
        #expect(message.contains("Time Travel"))
    }

    @Test(arguments: [
        ("BEGIN; CREATE TABLE a (x);", "cut"), ("CREATE TABLE a (x); ROLLBACK;", "ROLLBACK"), ("ATTACH 'x' AS y;", "ATTACH"), (".read x", "sqlite3"), ("-- nothing", "no statements"),
        ("INSERT INTO sqlite_schema VALUES ('table', 'x', 'x', 0, 'y');", "virtual table"), ("REINDEX;", "not usual"),
    ])
    func refusesWhatIsNotADump(_ text: String, _ reason: String) async throws {
        let target = try await FakeD1(""), session = try await target.connect(), count = target.server.requests.count
        let error = await failure { _ = try await DumpFixture(text).restore(session) }
        #expect(error?.localizedDescription.contains(reason) == true, "\(String(describing: error))")
        #expect(target.server.requests.count == count)
    }

    @Test func aReadOnlySessionRestoresNothing() async throws {
        let session = try await FakeD1("").connect(.interactive(readOnly: true))
        #expect(await failure { _ = try await DumpFixture("CREATE TABLE a (x);").restore(session) } == .unsupported("This connection is read-only."))
    }

    @Test func saysWhatDoesNotStay() async throws {
        let session = try await FakeD1("").connect()
        let report = try await DumpFixture("PRAGMA user_version = 7; PRAGMA foreign_keys = OFF; CREATE TABLE a (x);").restore(session)
        #expect(report.warnings == ["The file sets user_version, which its app may use, and this database cannot keep it."])
    }
}
