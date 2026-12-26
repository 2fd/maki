import DBCore
import DBNet
import Foundation
import Testing
@testable import DBRemoteSQLite

@Suite(.timeLimit(.minutes(1))) struct D1SessionTests {
    // MARK: Connecting

    @Test func checksItsSettingsBeforeAnyRequest() async throws {
        let http = HTTPClient(hosts: HTTPHosts([]))
        func problem(_ account: String = FakeD1.account, _ database: String = FakeD1.database, _ token: String? = FakeD1.reader) -> String {
            do { _ = try D1Service(D1Database(accountID: account, databaseID: database), token: token, http: http) } catch { return error.localizedDescription }
            return ""
        }
        #expect(problem() == "")
        #expect(problem("../../user/tokens").hasPrefix("The account ID is not valid"))
        #expect(problem(FakeD1.account, "my-database").hasPrefix("The database ID is not valid"))
        #expect(problem(FakeD1.account, FakeD1.database, nil).contains("Type an API token"))
        #expect(problem(FakeD1.account, FakeD1.database, "0123456789abcdef0123456789abcdef01234").contains("Global API Key"))
        #expect(problem(FakeD1.account, FakeD1.database, "cfk_FAKE").contains("Global API Key"))
    }

    @Test func aTokenThatIsNotGoodSaysSo() async throws {
        let d1 = try await FakeD1(), token = "cfut_wrongwrongwrongwrongwrongwrongwrongwrong"
        let error = await failure { _ = try await d1.connect(token: token) }
        guard case .authentication(let message) = error else { Issue.record("\(String(describing: error))"); return }
        #expect(message.contains("Invalid API Token") && !message.contains(token))
    }

    @Test func aDatabaseThatDoesNotExistSaysSo() async throws {
        let d1 = try await FakeD1()
        let other = try D1Service(D1Database(accountID: FakeD1.account, databaseID: "99999999-2222-4333-8444-555555555555"), token: FakeD1.reader,
                                  http: HTTPClient(hosts: HTTPHosts(["127.0.0.1"])), address: d1.server.url.appending(path: "client/v4"))
        #expect(await failure { _ = try await D1Session.connect(other, purpose: .interactive(readOnly: true), timeout: .seconds(5)) }
            == .connection("There is no D1 database with this ID in the account."))
    }

    // MARK: Who stops the changes

    @Test func theServerGuaranteesOnlyWhatItRefused() async throws {
        let d1 = try await FakeD1()
        #expect(await (try d1.connect(.agent(readOnly: true), token: FakeD1.reader)).readOnlyGuarantee.isByServer)
        let writer = await (try d1.connect(.agent(readOnly: true))).readOnlyGuarantee
        #expect(!writer.isByServer && writer.reason.contains("the token could make them"))
        // Only the harmless question, and never an export.
        #expect(Set(d1.server.requests.compactMap { $0.json["action"] as? String }) == ["poll"])
        #expect(!d1.server.paths().contains { $0.contains("export") })

        for answer in [(500, "{}"), (200, "<html>"), (403, #"{"success":false,"errors":[{"code":9109,"message":"?"}],"result":null}"#), (429, "")] {
            d1.change { $0.importAnswer = answer }
            let guarantee = await (try d1.connect(.agent(readOnly: true))).readOnlyGuarantee
            #expect(guarantee == .app(reason: "This app blocks changes. It could not check whether the token can make them."), "\(answer)")
        }
    }

    /// TX-1: D1 saves the statements of one request together.
    @Test func inATransactionItIsAllOrNothing() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(.agent(readOnly: false)), atomic = ExecuteOptions(isAtomic: true)
        let before = d1.statements.count
        #expect(await failure { _ = try await session.execute("DELETE FROM orders; INSERT INTO nope VALUES (1)", options: atomic) }?.localizedDescription.contains("nope") == true)
        #expect(try d1.engine.texts("SELECT count(*) FROM orders") == ["3"])
        let results = try await session.execute("DELETE FROM orders WHERE id = 1; SELECT count(*) FROM orders", options: atomic)
        #expect(results.map(\.affectedRows) == [1, nil] && results.last?.rows == [[.int(2)]])
        #expect(d1.statements.dropFirst(before).map(\.count) == [2, 2])
    }

    @Test func theWindowKnowsWhatTheTokenCanDo() async throws {
        let d1 = try await FakeD1()
        #expect(try await d1.connect(.interactive(readOnly: false), token: FakeD1.reader).userAccess() == .readOnly)
        let writer = try await d1.connect(.interactive(readOnly: false))
        #expect(try await writer.userAccess() == .readWrite)
        d1.change { $0.importAnswer = (500, "{}") }
        #expect(try await writer.userAccess() == nil)
    }

    // MARK: Reading

    @Test func showsWhatAStatementGives() async throws {
        let session = try await FakeD1().connect(.agent(readOnly: true), token: FakeD1.reader)
        let result = try await session.one("SELECT c.id, o.id, name, total, notes, X'00ff' AS raw FROM customers c JOIN orders o ON customer = c.id ORDER BY o.id -- all of them", rowLimit: 2)
        // Two columns with the same name are two.
        #expect(result.columns.map(\.name) == ["id", "id", "name", "total", "notes", "raw"])
        #expect(result.columns.map(\.kind) == [.integer, .integer, .text, .decimal, .other, .binary])
        #expect(result.rows == [[.int(1), .int(1), .text("Ada"), .double(9.5), .null, .bytes(Data([0, 255]))], [.int(1), .int(2), .text("Ada"), .int(20), .null, .bytes(Data([0, 255]))]])
        #expect(result.isTruncated && result.rowsRead == 6 && result.affectedRows == nil)
        #expect(try await session.execute("  -- nothing", options: ExecuteOptions()) == [])
    }

    @Test func marksTheNumbersThatD1Rounds() async throws {
        let session = try await FakeD1().connect(.interactive(readOnly: true))
        let result = try await session.one("SELECT 9007199254740991 AS a, 9007199254740993 AS b, -9223372036854775807 AS c, 1e300 AS d, 0.1 AS e, 9e999 AS f")
        #expect(result.rows == [[.int(9_007_199_254_740_991), .decimal("≈9007199254740992"), .decimal("≈-9223372036854776000"), .double(1e300), .double(0.1), .null]])
        #expect(result.notices.count == 1 && result.notices[0].contains("“b” and “c”") && result.notices[0].contains("CAST"))
    }

    @Test func sendsOneCleanStatement() async throws {
        let d1 = try await FakeD1("CREATE TABLE t (a TEXT); INSERT INTO t VALUES ('x;y'), ('--'), ('z');", rules: .init(splitsBadly: true))
        let session = try await d1.connect(.agent(readOnly: true), token: FakeD1.reader)
        let result = try await session.one("SELECT a /* ; DROP TABLE t */ FROM t\r\n WHERE a = 'x;y' OR a = '--';")
        #expect(result.rows == [[.text("x;y")], [.text("--")]])
        let sent = try #require(d1.statements.last?.first)
        #expect(sent.sql == "SELECT a FROM t WHERE a = ?1 OR a = ?2" && sent.params == ["x;y", "--"])
        // A name cannot be a parameter.
        #expect(await failure { _ = try await session.one("SELECT 1 AS \"a;b\"") }?.localizedDescription.contains("cannot be sent") == true)
    }

    @Test(arguments: [
        "INSERT INTO customers (name) VALUES ('x')", "WITH a AS (SELECT 1) DELETE FROM customers", "WITH a AS (SELECT 1) REPLACE INTO customers (name) VALUES ('x')",
        "SELECT 1; SELECT 2", "PRAGMA optimize", "PRAGMA foreign_keys = OFF", "PRAGMA foreign_keys(0)", "SELECT * FROM pragma_optimize", "SELECT * FROM 'pragma_optimize'",
        "SELECT load_extension('x')", "DROP TABLE customers", "EXPLAIN DELETE FROM customers", "CREATE TABLE x (a)", "BEGIN", "SELECT 'a", "", "VACUUM", "ATTACH 'x' AS y",
    ])
    func aReadOnlySessionSendsNothingElse(_ sql: String) async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(.agent(readOnly: true)), sent = d1.server.requests.count
        if sql.isEmpty { return }
        guard case .unsupported = await failure({ _ = try await session.one(sql) }) else { Issue.record("it was sent"); return }
        #expect(d1.server.requests.count == sent)
    }

    @Test(arguments: ["PRAGMA table_info(customers)", "PRAGMA main.index_list('customers')", "VALUES (1)", "EXPLAIN QUERY PLAN SELECT 1", "WITH a AS (SELECT replace('a', 'a', 'b')) SELECT * FROM a",
                      "SELECT name FROM pragma_table_info('customers')", "SELECT \"name\", [id] FROM `customers`"])
    func aReadOnlySessionReads(_ sql: String) async throws {
        #expect(!(try await FakeD1().connect(.agent(readOnly: true), token: FakeD1.reader).one(sql)).rows.isEmpty)
    }

    /// The last line of defense: D1 says that a read wrote.
    @Test func aReadThatWritesIsAnAlarm() async throws {
        let d1 = try await FakeD1(rules: .init(reportsWrites: true))
        guard case .server(let error) = await failure({ _ = try await d1.connect(.agent(readOnly: true)).one("SELECT 1") }) else { Issue.record("no alarm"); return }
        #expect(error.code == ServerError.readChangedDatabase && error.message.contains("1 row written") && error.message.contains("already saved"))
        #expect(await failure { _ = try await d1.connect().one("SELECT 1") } == nil)
    }

    /// The statements of the app count too: the lists, the rows of a table, and a copy.
    @Test func noPathIsLeftOutOfTheAlarm() async throws {
        let d1 = try await FakeD1(.shop + "ANALYZE;"), session = try await d1.connect(.agent(readOnly: true)), file = try DumpFixture()
        let table = ObjectRef(name: "customers")
        let paths: [(String, () async throws -> Void)] = [
            ("schema", { _ = try await session.listObjects(schema: nil) }), ("table", { _ = try await session.describe(table) }), ("rows", { _ = try await session.browse(BrowseRequest(object: table)) }),
            ("count", { _ = try await session.count(table, filter: .none) }), ("ping", { try await session.ping() }), ("explain", { _ = try await session.one("EXPLAIN SELECT 1") }),
            ("dump", { _ = try await file.dump(session) }),
        ]
        for (name, read) in paths { #expect(await failure(read) == nil, "\(name)") }
        d1.change { $0.reportsWrites = true }
        for (name, read) in paths {
            guard case .server(let error) = await failure(read) else { Issue.record("no alarm for \(name)"); continue }
            #expect(error.code == ServerError.readChangedDatabase, "\(name)")
        }
        // One of a person that can write says what it wants.
        #expect(await failure { _ = try await d1.connect().listObjects(schema: nil) } == nil)
    }

    // MARK: Errors

    @Test func placesTheErrorInTheTextOfTheUser() async throws {
        let session = try await FakeD1().connect()
        let text = "SELECT 'é';\n  /* two */ SELECT id\n FRM customers"
        guard case .server(let error) = await failure({ _ = try await session.one(text) }) else { Issue.record("no error"); return }
        #expect(error.code == "SQLITE_ERROR" && error.message.contains("syntax error"))
        #expect(error.position == (text as NSString).range(of: "customers").location)
        guard case .server(let missing) = await failure({ _ = try await session.one("SELECT * FROM nope") }) else { Issue.record("no error"); return }
        #expect(missing.message == "no such table: nope" || missing.message.hasPrefix("no such table: nope"))
    }

    @Test func aTokenThatOnlyReadsCannotWrite() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(token: FakeD1.reader)
        guard case .server(let error) = await failure({ _ = try await session.one("DELETE FROM orders") }) else { Issue.record("no error"); return }
        #expect(error.message.contains("permission") && error.hint?.contains("D1 Edit") == true)
        #expect(try d1.engine.texts("SELECT count(*) FROM orders") == ["3"])
    }

    @Test func explainsTheLimits() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        d1.change { $0.raw = { _, peer in try await peer.answer("", status: 429, headers: ["retry-after": "240"]); return true } }
        guard case .server(let error) = await failure({ _ = try await session.one("SELECT 1") }) else { Issue.record("no error"); return }
        #expect(error.code == "429" && error.message.contains("for 4 minutes") && error.message.contains("dashboard"))
        d1.change { $0.raw = { _, peer in
            try await peer.answer(#"{"success":false,"errors":[{"code":7429,"message":"D1 DB is overloaded."}],"messages":[],"result":null}"#, status: 429)
            return true
        } }
        guard case .server(let busy) = await failure({ _ = try await session.one("SELECT 1") }) else { Issue.record("no error"); return }
        #expect(busy.code == "7429" && !busy.message.contains("dashboard"))
    }

    // MARK: Changes that nobody can confirm

    @Test(arguments: [0, 1, 2, 3])
    func aChangeWithoutAnAnswerIsUnknown(_ way: Int) async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        d1.change { $0.raw = { _, peer in
            switch way {
            case 0: peer.reset()
            case 1: try await peer.answer("Bad gateway", status: 502)
            case 2: try await peer.answer(#"{"success":false,"errors":[{"code":7500,"message":"Network connection lost."}],"messages":[],"result":null}"#, status: 500)
            default: try await peer.answer(#"{"success":true,"errors":[],"result":[{"results":{"columns":[],"ro"#)
            }
            return true
        } }
        let count = d1.server.requests.count
        guard case .outcomeUnknown = await failure({ _ = try await session.one("UPDATE orders SET total = 1") }) else { Issue.record("it must be unknown"); return }
        // Never again by itself.
        #expect(d1.server.requests.count == count + 1)
        let read = await failure { _ = try await session.one("SELECT 1") }
        if case .outcomeUnknown = read { Issue.record("a read has no outcome") }
        #expect(read != nil)
    }

    @Test func stoppingAChangeDoesNotSayThatItStopped() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        d1.change { $0.raw = { _, _ in try await Task.sleep(for: .seconds(30)); return true } }
        let count = d1.server.requests.count
        async let change = failure { _ = try await session.one("DELETE FROM orders") }
        #expect(await eventually { d1.server.requests.count == count + 1 })
        await session.cancel()
        guard case .outcomeUnknown = await change else { Issue.record("it must be unknown"); return }
        async let read = failure { _ = try await session.one("SELECT 1") }
        #expect(await eventually { d1.server.requests.count == count + 2 })
        await session.cancel()
        #expect(await read == .cancelled)
        guard case .timeout = await failure({ _ = try await session.one("SELECT 1", timeout: .milliseconds(100)) }) else { Issue.record("no timeout"); return }
        guard case .outcomeUnknown = await failure({ _ = try await session.one("DELETE FROM orders", timeout: .seconds(1)) }) else { Issue.record("it must be unknown"); return }
    }

    @Test func aStatementThatD1ReadsAsTwoIsUnknown() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        d1.change { $0.raw = { _, peer in
            let one = #"{"results":{"columns":[],"rows":[]},"success":true,"meta":{"changes":1}}"#
            try await peer.answer(#"{"success":true,"errors":[],"messages":[],"result":[\#(one),\#(one)]}"#)
            return true
        } }
        guard case .outcomeUnknown(let message) = await failure({ _ = try await session.one("DELETE FROM orders") }) else { Issue.record("it must be unknown"); return }
        #expect(message.contains("2 statements, and it was 1"))
        guard case .protocolViolation = await failure({ _ = try await session.one("SELECT 1") }) else { Issue.record("a read has no outcome"); return }
    }

    // MARK: Writing

    @Test func runsEachStatementByItself() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        let trigger = "CREATE TRIGGER t AFTER INSERT ON orders BEGIN\n  UPDATE orders SET total = 7 WHERE id = new.id; -- it's; here\n  SELECT 1;\nEND"
        let results = try await session.execute("\(trigger); INSERT INTO orders (customer) VALUES (3); UPDATE customers SET notes = 'a;b' WHERE id > 1; SELECT total FROM orders WHERE customer = 3", options: ExecuteOptions())
        #expect(results.map(\.affectedRows) == [nil, 1, 2, nil] && results[3].rows == [[.int(7)]])
        #expect(try d1.engine.texts("SELECT notes FROM customers") == ["NULL", "a;b", "a;b"])
        #expect(d1.statements.suffix(4).allSatisfy { $0.count == 1 })
        #expect(try d1.engine.texts("SELECT sql FROM sqlite_schema WHERE name = 't'")[0].contains("BEGIN\n  UPDATE"))
    }

    @Test func refusesATransactionBeforeItRunsAnything() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(), count = d1.server.requests.count
        #expect(await failure { _ = try await session.one("DELETE FROM orders; ROLLBACK") }?.localizedDescription.contains("no transactions") == true)
        #expect(d1.server.requests.count == count)
    }

    // MARK: Tables

    @Test func listsAndDescribesTheTables() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect(.interactive(readOnly: true), token: FakeD1.reader)
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["customers", "orders", "spent"])
        let structure = try await session.describe(ObjectRef(name: "orders"))
        #expect(structure.columns.map(\.name) == ["id", "customer", "total"] && structure.identityColumns == ["id"])
        #expect(structure.foreignKeys.first?.target.name == "customers" && structure.indexes.map(\.name) == ["orders_by_customer"])
        #expect(!d1.statements.joined().contains { $0.sql.contains("_cf_KV") })
        #expect(await failure { _ = try await session.describe(ObjectRef(name: "nope")) } != nil)
    }

    @Test func browsesWithEveryDigit() async throws {
        let d1 = try await FakeD1("""
            CREATE TABLE t (id INTEGER PRIMARY KEY, a, b REAL, c BLOB, d TEXT);
            INSERT INTO t VALUES (9223372036854775807, '9007199254740993', 1, X'01', 'é;--'), (9007199254740993, 5, -9e999, NULL, CAST(X'610062' AS TEXT)), (2, 2.0, 0.1, X'', CAST(X'FF' AS TEXT)), (10, NULL, 1e300, NULL, NULL);
            """)
        let session = try await d1.connect(.interactive(readOnly: true))
        let result = try await session.browse(BrowseRequest(object: ObjectRef(name: "t"), sort: [SortOrder(column: "id", ascending: false)]))
        #expect(result.rows == [
            [.int(.max), .text("9007199254740993"), .double(1), .bytes(Data([1])), .text("é;--")],
            [.int(9_007_199_254_740_993), .int(5), .double(-.infinity), .null, .text("a\0b")],
            [.int(10), .null, .double(1e300), .null, .null],
            [.int(2), .double(2), .double(0.1), .bytes(Data()), .text("\u{FFFD}")],
        ])
        #expect(result.columns.map(\.name) == ["id", "a", "b", "c", "d"] && result.columns.map(\.typeName) == ["INTEGER", "", "REAL", "BLOB", "TEXT"] && result.notices.isEmpty)
        let one = try await session.browse(BrowseRequest(object: ObjectRef(name: "t"), filter: .conditions([FilterCondition(column: "id", value: "9007199254740993")], matchAll: true)))
        #expect(one.rows.count == 1 && one.rowsRead != nil)
        #expect(try await session.count(ObjectRef(name: "t"), filter: .raw("b > 0")) == RowCount(value: 3, isEstimate: false))
    }

    @Test func aTableWithAllTheColumnsIsMarkedAsNotExact() async throws {
        let names = (1...100).map { "c\($0)" }
        let d1 = try await FakeD1("CREATE TABLE wide (\(names.joined(separator: ", ")), PRIMARY KEY (c1)); INSERT INTO wide (c1, c2) VALUES (1, 9007199254740993)")
        let result = try await d1.connect().browse(BrowseRequest(object: ObjectRef(name: "wide")))
        #expect(result.columns.count == 100 && result.rows[0][1] == .decimal("≈9007199254740992") && result.notices.count == 1)
    }

    @Test func readsManyTablesInGroups() async throws {
        let d1 = try await FakeD1((0..<120).map { "CREATE TABLE t\($0) (a);" }.joined()), session = try await d1.connect()
        let results = try await session.read((0..<120).map { "PRAGMA table_info(t\($0))" })
        #expect(results.count == 120 && results.allSatisfy { $0.rows.count == 1 } && d1.statements.suffix(3).map(\.count) == [50, 50, 20])
    }

    // MARK: Editing

    private func columns(_ session: D1Session, _ table: String) async throws -> [ColumnInfo] { try await session.describe(ObjectRef(name: table)).columns }

    @Test func savesTheChangesOfAReview() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        let changes = ChangeSet(object: ObjectRef(name: "customers"), columns: try await columns(session, "customers"), changes: [
            .insert(values: ["id": .int(9_007_199_254_740_993), "name": .text("Zoé; --"), "notes": .bytes(Data([0, 1]))]),
            .update(identity: ["id": .int(1)], values: ["name": .text("it's")]), .delete(identity: ["id": .int(3)]),
        ])
        #expect(try await session.preview(changes).count == 3)
        try await session.apply(changes)
        #expect(try d1.engine.texts("SELECT id || name FROM customers ORDER BY id") == ["1it's", "2Bob", "9007199254740993Zoé; --"])
        #expect(d1.statements.last?.count == 6)
    }

    @Test func undoesEverythingWhenARowIsGone() async throws {
        let d1 = try await FakeD1(), session = try await d1.connect()
        let changes = ChangeSet(object: ObjectRef(name: "customers"), columns: try await columns(session, "customers"), changes: [
            .update(identity: ["id": .int(1)], values: ["name": .text("changed")]), .update(identity: ["id": .int(99)], values: ["name": .text("gone")]),
        ])
        #expect(await failure { try await session.apply(changes) }
            == .conflict("Change 2 of 2 matched 0 rows instead of one: the row changed or was deleted meanwhile. Nothing was changed."))
        #expect(try d1.engine.texts("SELECT name FROM customers WHERE id = 1") == ["Ada"])
        let broken = ChangeSet(object: changes.object, columns: changes.columns, changes: [changes.changes[0], .insert(values: ["name": .text("x"), "email": .text("bob@example.com")])])
        guard case .server(let error) = await failure({ try await session.apply(broken) }) else { Issue.record("no error"); return }
        #expect(error.code == "SQLITE_CONSTRAINT" && error.message.hasSuffix("Nothing was changed."))
        #expect(try d1.engine.texts("SELECT name FROM customers WHERE id = 1") == ["Ada"])
    }

    @Test func rowsWithoutAKeyAreOnlyChangedInTheTableThatWasRead() async throws {
        let d1 = try await FakeD1("CREATE TABLE t (a); INSERT INTO t VALUES ('x'), ('y')"), session = try await d1.connect()
        let changes = ChangeSet(object: ObjectRef(name: "t"), columns: try await columns(session, "t"), changes: [.update(identity: ["rowid": .int(2)], values: ["a": .text("z")])])
        guard case .conflict = await failure({ try await session.apply(changes) }) else { Issue.record("nobody read it"); return }
        #expect(try await session.browse(BrowseRequest(object: changes.object)).rows == [[.int(1), .text("x")], [.int(2), .text("y")]])
        try await session.apply(changes)
        #expect(try d1.engine.texts("SELECT a FROM t") == ["x", "z"])
        try d1.engine.script("CREATE TABLE n (a); INSERT INTO n SELECT a FROM t ORDER BY a DESC; DROP TABLE t; ALTER TABLE n RENAME TO t")
        #expect(await failure { try await session.apply(changes) } == RowGuard.otherTable)
        #expect(try d1.engine.texts("SELECT a FROM t") == ["z", "x"])
    }

    @Test func aReadOnlySessionSavesNothing() async throws {
        let session = try await FakeD1().connect(.interactive(readOnly: true))
        let changes = ChangeSet(object: ObjectRef(name: "customers"), columns: try await columns(session, "customers"), changes: [.delete(identity: ["id": .int(1)])])
        #expect(await failure { try await session.apply(changes) } == .unsupported("This session is read-only."))
        await session.close()
        #expect(await !session.isAlive)
        #expect(await failure { try await session.ping() } == .connection("The session is closed."))
    }
}
