import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBRemoteSQLite

@Suite(.timeLimit(.minutes(1))) struct LibSQLDumpTests {
    private static let rows = "CREATE TABLE t (a TEXT, b); INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) SELECT 'row ' || i, i FROM n;"

    // MARK: Copies

    @Test func theCopyIsTheSameDatabase() async throws {
        let libSQL = try await FakeLibSQL(.everything, rules: .init(token: FakeLibSQL.full)), session = try await libSQL.connect(.agent(readOnly: true), token: FakeLibSQL.reader), file = try DumpFixture()
        let report = try await file.dump(session)
        #expect(report.warnings == [] && report.items == 11 && report.objects == 6)
        let copy = try RealSQLite(dump: try file.text)
        #expect(try copy.contents() == libSQL.engine.contents())
        #expect(try copy.texts("SELECT name || seq FROM sqlite_sequence") == ["counted3"])
        // One transaction for everything.
        #expect(libSQL.statements.reversed().prefix { $0 != "SELECT name FROM sqlite_schema WHERE type = 'index' AND sql LIKE '%libsql_vector_idx%'" }.count { $0 == "BEGIN" } == 1)
        #expect(await eventually { libSQL.openStreams == 0 })
    }

    @Test func theCopyIsOfOneMoment() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: true)), file = try DumpFixture()
        let report = try await file.dump(session) { progress in if progress.current == "orders" { try? libSQL.engine.script("DELETE FROM orders") } }
        #expect(report.warnings == [] && report.items == 6)
        #expect(try libSQL.engine.texts("SELECT count(*) FROM orders") == ["0"])
    }

    @Test func goesOnAfterTheServerEndsTheTransaction() async throws {
        let libSQL = try await FakeLibSQL(Self.rows), session = try await libSQL.connect(.agent(readOnly: true)), file = try DumpFixture()
        libSQL.change { $0.longestTransaction = 4 }
        let report = try await file.dump(session)
        #expect(report.items == 3000 && report.warnings.count == 1 && report.warnings[0].contains("may not be of a single moment"))
        #expect(try RealSQLite(dump: try file.text).contents() == libSQL.engine.contents())
    }

    @Test func goesOnFromTheLastRowOfACutAnswer() async throws {
        let libSQL = try await FakeLibSQL(Self.rows), session = try await libSQL.connect(.agent(readOnly: true)), file = try DumpFixture()
        let report = try await file.dump(session) { progress in if progress.current == "t", progress.completedObjects == 0 { libSQL.change { if $0.cutAfter == nil { $0.cutAfter = 123 } } } }
        #expect(report.items == 3000 && report.warnings.count == 1)
        #expect(try RealSQLite(dump: try file.text).contents() == libSQL.engine.contents())
    }

    @Test func aServerThatIsGoneEndsTheCopy() async throws {
        let libSQL = try await FakeLibSQL(Self.rows), session = try await libSQL.connect(.agent(readOnly: true)), file = try DumpFixture()
        let error = await failure { _ = try await file.dump(session) { progress in if progress.current == "t" { libSQL.change { $0.answer = { _, peer in peer.reset(); return true } } } } }
        guard case .connection = error else { Issue.record("\(String(describing: error))"); return }
    }

    /// The server ends the answer without a word at such a text.
    @Test func textThatIsNotUTF8KeepsItsBytes() async throws {
        let libSQL = try await FakeLibSQL("CREATE TABLE t (a); INSERT INTO t VALUES ('one'), (CAST(X'61FF62' AS TEXT)), ('\u{FFFD}'), (X'00'), (-9e999)"), file = try DumpFixture()
        let report = try await file.dump(try await libSQL.connect(.agent(readOnly: true)))
        #expect(report.items == 5)
        #expect(try RealSQLite(dump: try file.text).contents() == libSQL.engine.contents())
    }

    @Test func aSmallerServerGivesACopyWithAWarning() async throws {
        let libSQL = try await FakeLibSQL(.everything, rules: .init(isSyncServer: true)), file = try DumpFixture()
        let report = try await file.dump(try await libSQL.connect(.interactive(readOnly: true)))
        #expect(report.items == 11 && report.warnings.count == 1)
        #expect(try RealSQLite(dump: try file.text).contents() == libSQL.engine.contents())
    }

    // MARK: Restores

    @Test func whatIsRestoredIsTheSameDatabase() async throws {
        let source = try await FakeLibSQL(.everything), target = try await FakeLibSQL(""), file = try DumpFixture(), seen = Mutex<[DumpProgress]>([])
        _ = try await file.dump(try await source.connect())
        let report = try await file.restore(try await target.connect()) { progress in seen.withLock { $0.append(progress) } }
        #expect(try target.engine.contents() == source.engine.contents())
        #expect(report.objects == 6 && report.items == 11 && report.warnings == [])
        #expect(try target.engine.texts("SELECT name || seq FROM sqlite_sequence") == ["counted3"])
        #expect(seen.withLock { $0.last?.bytes } == report.bytes && target.statements.count { $0 == "COMMIT" } == 1)
        #expect(await eventually { target.openStreams == 0 })
    }

    @Test func whatFindsRowsByNumberStillFindsThem() async throws {
        let source = try await FakeLibSQL(.searchable), file = try DumpFixture()
        #expect(try await file.dump(try await source.connect(.agent(readOnly: true))).warnings == [])
        let libSQL = try await FakeLibSQL("")
        _ = try await file.restore(try await libSQL.connect())
        #expect(try libSQL.engine.texts(.foundByNumber) == ["4b", "9a", "g3", "three=three", "two=two"])
    }

    @Test func aFailureLeavesTheDatabaseAsItWas() async throws {
        let target = try await FakeLibSQL(), before = try target.engine.contents()
        let file = try DumpFixture("CREATE TABLE a (x);\nINSERT INTO a VALUES (1);\nINSERT INTO customers (id, name) VALUES (1, 'secret value');\n")
        guard case .server(let error) = await failure({ _ = try await file.restore(try await target.connect()) }) else { Issue.record("no error"); return }
        #expect(error.message.contains("UNIQUE") && error.message.hasSuffix("Nothing was changed.") && error.message.contains("INSERT INTO customers") && !error.message.contains("secret"))
        #expect(try target.engine.contents() == before)
        #expect(await eventually { target.openTransactions == 0 })
    }

    @Test func replacesWhatExists() async throws {
        let target = try await FakeLibSQL(), session = try await target.connect(), file = try DumpFixture(), before = try target.engine.contents()
        _ = try await file.dump(session)
        try target.engine.script("DELETE FROM orders; UPDATE customers SET name = 'x'")
        #expect(await failure { _ = try await file.restore(session) } != nil)
        _ = try await file.restore(session, replacing: true)
        #expect(try target.engine.contents() == before)
        #expect(await failure { _ = try await DumpFixture("CREATE TABLE customers (id);").restore(session, replacing: true) }?.localizedDescription.contains("“orders”") == true)
        #expect(try target.engine.contents() == before)
    }

    private static func manyRows() throws -> DumpFixture {
        try DumpFixture("CREATE TABLE t (a);\n" + (0..<900).map { "INSERT INTO t VALUES (\($0));\n" }.joined())
    }

    @Test func goesInPartsWhenTheTransactionIsTooLong() async throws {
        let target = try await FakeLibSQL(""), session = try await target.connect()
        target.change { $0.longestTransaction = 3 }
        #expect(try await Self.manyRows().restore(session).items == 900)
        #expect(try target.engine.texts("SELECT count(*) || '-' || sum(a) FROM t") == ["900-404550"])
    }

    /// The server took the transaction away because somebody else writes: in the middle of the file, and at its COMMIT.
    @Test(arguments: [3, 5]) func goesInPartsWhenAnotherClientWantsToWrite(_ requests: Int) async throws {
        let target = try await FakeLibSQL(""), session = try await target.connect()
        target.change { $0.requestsUntilTimeout = requests }
        let report = try await Self.manyRows().restore(session)
        #expect(report.items == 900 && report.warnings.isEmpty)
        #expect(try target.engine.texts("SELECT count(*) || '-' || sum(a) FROM t") == ["900-404550"])
        #expect(target.statements.count { $0 == "COMMIT" } == 5)
        #expect(await eventually { target.openStreams == 0 })
    }

    /// Another error of the server is still an error, also with a busy one.
    @Test func aServerWithoutRoomIsAnError() async throws {
        let target = try await FakeLibSQL(""), session = try await target.connect()
        target.change { $0.answer = { request, peer in
            guard String(decoding: request.body, as: UTF8.self).contains("BEGIN IMMEDIATE") else { return false }
            try await peer.answer(#"{"baton":null,"base_url":null,"results":[{"type":"ok","response":{"type":"execute","result":{"cols":[],"rows":[],"affected_row_count":0}}},{"type":"error","error":{"message":"Server cannot handle additional transactions","code":"TRANSACTION_BUSY"}}]}"#)
            return true
        } }
        #expect(await failure { _ = try await Self.manyRows().restore(session) }?.localizedDescription.contains("Server cannot handle additional transactions. Nothing was changed.") == true)
        #expect(try target.engine.texts("SELECT count(*) FROM sqlite_schema") == ["0"])
    }

    @Test func saysThatTheTriggersRan() async throws {
        let sql = "CREATE TABLE t (a); CREATE TABLE log (a); CREATE TRIGGER logs AFTER INSERT ON t BEGIN INSERT INTO log VALUES (new.a); END; CREATE TRIGGER other AFTER DELETE ON t BEGIN SELECT 1; END;"
        let warning = "The triggers of the database ran for the restored rows, and could change them or write in other tables: “logs of t”.", file = try DumpFixture("INSERT INTO t VALUES (1); INSERT INTO log VALUES (1);")
        let libSQL = try await FakeLibSQL(sql), d1 = try await FakeD1(sql)
        #expect(try await file.restore(try await libSQL.connect()).warnings == [warning])
        #expect(try await file.restore(try await d1.connect()).warnings == [warning])
        #expect(try libSQL.engine.texts("SELECT count(*) FROM log") == ["2"])
        // Its own triggers come after the rows.
        #expect(try await DumpFixture("CREATE TABLE n (a); INSERT INTO n VALUES (1); CREATE TRIGGER x AFTER INSERT ON n BEGIN SELECT 1; END;").restore(try await libSQL.connect()).warnings.isEmpty)
    }

    @Test func saysHowFarItGotInParts() async throws {
        let target = try await FakeLibSQL("", rules: .init(isSyncServer: true)), session = try await target.connect()
        let file = try DumpFixture("CREATE TABLE t (a UNIQUE);\n" + (0..<450).map { "INSERT INTO t VALUES (\($0 % 420));\n" }.joined())
        guard case .server(let error) = await failure({ _ = try await file.restore(session) }) else { Issue.record("no error"); return }
        #expect(error.message.hasSuffix("What the file has until line 400 is saved."), "\(error.message)")
        #expect(try target.engine.texts("SELECT count(*) FROM t") == ["399"] && target.engine.isAutocommit)
    }

    @Test func aLostConnectionIsNotALostCommit() async throws {
        let target = try await FakeLibSQL(""), session = try await target.connect(), file = try DumpFixture("CREATE TABLE t (a); INSERT INTO t VALUES (1);")
        target.change { $0.answer = { request, peer in
            guard String(decoding: request.body, as: UTF8.self).contains("\"batch\"") else { return false }
            if request.path == "/v3/pipeline" { peer.reset(); return true }
            return false
        } }
        #expect(await failure { _ = try await file.restore(session) }?.localizedDescription.hasSuffix("Nothing was changed.") == true)
        // The first one still has the transaction of the stream that it lost.
        let other = try await FakeLibSQL("")
        other.change { $0.answer = { request, peer in
            guard String(decoding: request.body, as: UTF8.self).contains("COMMIT") else { return false }
            peer.reset()
            return true
        } }
        guard case .outcomeUnknown = await failure({ _ = try await file.restore(try await other.connect()) }) else { Issue.record("it must be unknown"); return }
    }

    @Test func rowsWithoutTheirParentAreReported() async throws {
        let target = try await FakeLibSQL("")
        let file = try DumpFixture("CREATE TABLE b (a REFERENCES c (id)); INSERT INTO b VALUES (1), (2); CREATE TABLE c (id INTEGER PRIMARY KEY); INSERT INTO c VALUES (1);")
        #expect(try await file.restore(try await target.connect()).warnings == ["1 row of “b” points to rows that do not exist. The file or the database already had them so."])
    }

    @Test func aReadOnlySessionRestoresNothing() async throws {
        let session = try await FakeLibSQL("").connect(.interactive(readOnly: true))
        #expect(await failure { _ = try await DumpFixture("CREATE TABLE a (x);").restore(session) } == .unsupported("This connection is read-only."))
    }
}
