import DBCore
import DBNet
import Foundation
import Synchronization
import Testing
@testable import DBRemoteSQLite

@Suite(.timeLimit(.minutes(1))) struct LibSQLSessionTests {
    // MARK: Connecting

    @Test func saysWhatServerItIs() async throws {
        let session = try await FakeLibSQL().connect()
        #expect(await session.serverInfo == ServerInfo(product: "libSQL", version: "0.24.33"))
        try await session.ping()
        #expect(try await FakeLibSQL(rules: .init(version: nil)).connect().serverInfo.version.hasPrefix("3."))
    }

    @Test func aTokenThatIsNotGoodSaysSo() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(token: FakeLibSQL.full)), token = "eyJhbGciOiJFZERTQSJ9.eyJhIjoieHh4In0.d3Jvbmc"
        guard case .authentication(let message) = await failure({ _ = try await libSQL.connect(token: token) }) else { Issue.record("no error"); return }
        #expect(message.contains("did not accept the token") && !message.contains(token))
        #expect(await failure { _ = try await libSQL.connect(token: FakeLibSQL.full) } == nil)
        // The page of the version needs none, so it gets none.
        #expect(libSQL.server.requests.filter { $0.path == "/version" }.allSatisfy { $0.token == nil })
    }

    @Test func anAddressWithoutADatabaseSaysSo() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(answer: { _, peer in try await peer.answer(#"{"error":"database not found"}"#, status: 404); return true }))
        guard case .connection(let message) = await failure({ _ = try await libSQL.connect() }) else { Issue.record("no error"); return }
        #expect(message.hasPrefix("There is no database at “127.0.0.1”."))
    }

    @Test func aTokenOnlyTravelsEncrypted() async throws {
        let config = ConnectionConfig(name: "x", engine: .sqlite, hosts: [HostPort(host: "db.example.com", port: 8080)], password: FakeLibSQL.full, tls: TLSConfig(mode: .disable), service: .libSQL)
        guard case .tls(let message) = await failure({ _ = try await LibSQLDriver.connect(config: config, purpose: .interactive(readOnly: true), connectTimeout: .seconds(5)) }) else { Issue.record("it was sent"); return }
        #expect(message.contains("without encryption") && !message.contains(FakeLibSQL.full))
    }

    @Test func theDriverOpensAServerOfThisMac() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(encryptionKey: "c2VjcmV0"))
        let config = ConnectionConfig(name: "x", engine: .sqlite, hosts: [HostPort(host: "127.0.0.1", port: libSQL.server.port)], tls: TLSConfig(mode: .disable), options: ["remote_encryption_key": "c2VjcmV0"], service: .libSQL)
        let session = try await LibSQLDriver.connect(config: config, purpose: .interactive(readOnly: true), connectTimeout: .seconds(20))
        #expect(try await session.one("SELECT 1").rows == [[.int(1)]] && session is any DumpingSession)
        await session.close()
        let other = ConnectionConfig(name: "x", engine: .sqlite, hosts: [HostPort(host: "h", port: 1)], service: .libSQL)
        #expect(await failure { _ = try await D1Driver.connect(config: other, purpose: .interactive(readOnly: true), connectTimeout: .seconds(1)) } != nil)
    }

    // MARK: Where a stream goes

    @Test func followsAStreamOnlyToAKnownPlace() throws {
        let cloud = try HranaAddress(HostPort(host: "shop-acme.turso.io", port: 443), isEncrypted: true), own = try HranaAddress(HostPort(host: "db.example.com", port: 8443), isEncrypted: true)
        let local = try HranaAddress(HostPort(host: "127.0.0.1", port: 8080), isEncrypted: false)
        #expect(own.url.absoluteString == "https://db.example.com:8443" && cloud.endpoint("v3/cursor").absoluteString == "https://shop-acme.turso.io/v3/cursor")
        #expect(try HranaAddress(HostPort(host: "::1", port: 8080), isEncrypted: false).url.absoluteString == "http://[::1]:8080")
        #expect(try cloud.following(nil) == cloud)
        #expect(try cloud.following("https://node-7.aws-us-east-1.turso.io/").endpoint("v3/pipeline").absoluteString == "https://node-7.aws-us-east-1.turso.io/v3/pipeline")
        #expect(try own.following("https://db.example.com/tenant").endpoint("v3/pipeline").absoluteString == "https://db.example.com/tenant/v3/pipeline")
        #expect(try local.following("http://127.0.0.1:9090").url.port == 9090)
        for (address, next) in [(cloud, "http://shop-acme.turso.io"), (cloud, "https://turso.io.evil.com"), (cloud, "https://evil.com"), (cloud, "https://turso.io"), (own, "https://x.turso.io"),
                                (own, "http://db.example.com:8443"), (own, "https://user:x@db.example.com"), (local, "https://evil.com"), (local, "ftp://127.0.0.1"), (local, ""), (own, "//evil.com"), (own, "https://db.example.com?x=1")] {
            #expect(throws: DBError.self, "\(next)") { try address.following(next) }
        }
    }

    @Test func nothingIsSentToAnotherPlace() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: true))
        let other = try await LoopbackServer { _, peer in try await peer.answer("{}") }
        libSQL.change { $0.baseURL = "http://localhost:\(other.port)" }
        #expect(await failure { _ = try await session.one("SELECT 1") }?.localizedDescription.contains("“localhost”") == true)
        #expect(other.requests.isEmpty)
        // The same host is good.
        libSQL.change { $0.baseURL = "http://127.0.0.1:\(libSQL.server.port)" }
        #expect(try await session.one("SELECT 1").rows == [[.int(1)]])
    }

    // MARK: Who stops the changes

    @Test func theServerGuaranteesOnlyWhatItRefused() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(token: FakeLibSQL.full))
        #expect(try await libSQL.connect(.agent(readOnly: true), token: FakeLibSQL.reader).readOnlyGuarantee.isByServer)
        let full = try await libSQL.connect(.agent(readOnly: true), token: FakeLibSQL.full).readOnlyGuarantee
        #expect(!full.isByServer && full.reason.contains("the token could make them"))
        // What the token says is not a proof, and neither is what an unknown program does.
        libSQL.change { $0.version = "other 1.0" }
        let unknown = try await libSQL.connect(.agent(readOnly: true), token: FakeLibSQL.reader).readOnlyGuarantee
        #expect(!unknown.isByServer && unknown.reason.contains("nobody could check it"))
        #expect(!libSQL.statements.contains { $0.contains("INSERT") || $0.contains("CREATE") || $0.contains("DELETE") })
        #expect(try await libSQL.connect(token: FakeLibSQL.full).readOnlyGuarantee == .unchecked)
    }

    @Test func theWindowKnowsWhatTheTokenCanDo() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(token: FakeLibSQL.full))
        #expect(try await libSQL.connect(token: FakeLibSQL.reader).userAccess() == .readOnly)
        #expect(try await libSQL.connect(token: FakeLibSQL.full).userAccess() == .readWrite)
    }

    // MARK: Reading

    @Test func readsInsideOfATransactionThatIsUndone() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: true)), before = libSQL.statements.count
        let result = try await session.one("SELECT c.id, o.id, name, total, notes, X'00ff10' AS raw, 9223372036854775807 AS big FROM customers c JOIN orders o ON customer = c.id ORDER BY o.id")
        #expect(result.rows[0] == [.int(1), .int(1), .text("Ada"), .double(9.5), .null, .bytes(Data([0, 255, 16])), .int(.max)] && result.rows.count == 3)
        #expect(result.columns.map(\.name) == ["id", "id", "name", "total", "notes", "raw", "big"] && result.columns.map(\.typeName) == ["INTEGER", "INTEGER", "TEXT", "REAL", "", "", ""])
        #expect(result.columns.map(\.kind) == [.integer, .integer, .text, .decimal, .text, .binary, .integer] && !result.isTruncated)
        #expect(libSQL.statements.dropFirst(before).map { String($0.prefix(8)) } == ["BEGIN", "SELECT c", "SELECT c", "ROLLBACK"])
        #expect(await eventually { libSQL.openStreams == 0 })
        #expect(try await session.execute(" ; ", options: ExecuteOptions()) == [])
    }

    @Test(arguments: ["DELETE FROM orders", "SELECT 1; SELECT 2", "PRAGMA user_version = 3", "PRAGMA optimize", "WITH a AS (SELECT 1) UPDATE orders SET total = 1", "DROP INDEX orders_by_customer", "COMMIT", "SELECT * FROM pragma_optimize"])
    func aReadOnlySessionAsksNothingAboutAChange(_ sql: String) async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: true)), before = libSQL.server.requests.count
        guard case .unsupported = await failure({ _ = try await session.one(sql) }) else { Issue.record("it was sent"); return }
        #expect(libSQL.server.requests.count == before)
    }

    @Test func theServerHasTheLastWord() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(saysThatNothingReads: true)), session = try await libSQL.connect(.agent(readOnly: true)), before = libSQL.statements.count
        #expect(await failure { _ = try await session.one("SELECT 1") }?.localizedDescription.contains("the server says that the statement can write") == true)
        #expect(libSQL.statements.dropFirst(before) == ["BEGIN", "SELECT 1"])
        #expect(await eventually { libSQL.openStreams == 0 })
    }

    @Test func doesNotRunOutsideOfItsTransaction() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: true)), before = libSQL.statements.count
        libSQL.change { $0.longestTransaction = 0 }
        #expect(await failure { _ = try await session.one("SELECT 1") } == .connection("The server ended the transaction, which was idle or took too long. Nothing of it was saved."))
        #expect(libSQL.statements.count == before + 2)
        // One that is gone without a word.
        libSQL.change { $0.longestTransaction = .max; $0.answer = { request, peer in
            guard request.path == "/v3/cursor" else { return false }
            try await peer.startChunks()
            try await peer.chunk("{\"baton\":\"x\",\"base_url\":null}\n")
            try await peer.endChunks()
            return true
        } }
        #expect(await failure { _ = try await session.one("SELECT 1") }?.localizedDescription.contains("so it was not run") == true)
    }

    @Test func stopsAtTheLimitOfRows() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: true))
        let result = try await session.one("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) SELECT i FROM n", rowLimit: 5)
        #expect(result.rows.count == 5 && result.isTruncated)
        #expect(await eventually { libSQL.openStreams == 0 })
        #expect(!(try await session.one("SELECT 1", rowLimit: 1)).isTruncated)
    }

    @Test func aCutAnswerIsNotAResult() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.interactive(readOnly: true))
        libSQL.change { $0.cutAfter = 2 }
        guard case .connection = await failure({ _ = try await session.one("SELECT * FROM customers") }) else { Issue.record("no error"); return }
        // Without an error of the network either.
        libSQL.change { $0.answer = { request, peer in
            guard request.path == "/v3/cursor" else { return false }
            try await peer.startChunks()
            for line in [#"{"baton":"x","base_url":null}"#, #"{"type":"step_begin","step":0,"cols":[{"name":"a"}]}"#, #"{"type":"row","row":[{"type":"integer","value":"1"}]}"#] { try await peer.chunk(line + "\n") }
            try await peer.endChunks()
            return true
        } }
        guard case .connection = await failure({ _ = try await session.one("SELECT 1") }) else { Issue.record("no error"); return }
    }

    @Test(arguments: [
        #"{"type":"step_begin","step":9,"cols":[]}"#, #"{"type":"row","row":[{"type":"integer","value":"1"}]}"#, #"{"type":"row","row":[{"type":"date"}]}"#, "[", #"{"type":"step_begin","step":0,"cols":[{"name":"a"}]"#,
        #"{"type":"step_error","step":-1,"error":{"message":"x"}}"#, #"{"type":"step_begin","step":99999999999999999999,"cols":[]}"#, String(repeating: "[", count: 100_000),
    ])
    func aHostileAnswerIsAnError(_ line: String) async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.interactive(readOnly: true))
        libSQL.change { $0.answer = { request, peer in
            guard request.path == "/v3/cursor" else { return false }
            try await peer.startChunks()
            try await peer.chunk("{\"baton\":null}\n\(line)\n")
            try await peer.endChunks()
            return true
        } }
        #expect(await failure { _ = try await session.one("SELECT 1") } != nil)
    }

    @Test func anInfiniteNumberIsNotNothing() async throws {
        let result = try await FakeLibSQL().connect(.interactive(readOnly: true)).one("SELECT 9e999 AS a, NULL AS b")
        #expect(result.rows == [[HranaValue.notFinite, .null]] && result.notices.count == 1)
    }

    @Test func stopsWhatRuns() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.interactive(readOnly: true)), before = libSQL.server.requests.count
        libSQL.change { $0.answer = { request, _ in
            if request.path == "/v3/cursor" { try await Task.sleep(for: .seconds(30)) }
            return false
        } }
        async let result = failure { _ = try await session.one("SELECT 1") }
        #expect(await eventually { libSQL.server.requests.count == before + 2 })
        await session.cancel()
        #expect(await result == .cancelled)
        guard case .timeout = await failure({ _ = try await session.one("SELECT 1", timeout: .milliseconds(100)) }) else { Issue.record("no timeout"); return }
        libSQL.change { $0.answer = nil }
        #expect(try await session.one("SELECT 1").rows == [[.int(1)]])
    }

    // MARK: Errors

    @Test func placesTheErrorInTheTextOfTheUser() async throws {
        let libSQL = try await FakeLibSQL()
        for purpose in [SessionPurpose.interactive(readOnly: true), .interactive(readOnly: false)] {
            let session = try await libSQL.connect(purpose)
            guard case .server(let error) = await failure({ _ = try await session.one("-- é\nSELECT id\n FRM customers WHERE 1") }) else { Issue.record("no error"); continue }
            #expect(error.code == "SQL_PARSE_ERROR" && error.position == 20, "\(error)")
            guard case .server(let missing) = await failure({ _ = try await session.one("SELECT id, nope FROM customers") }) else { Issue.record("no error"); continue }
            #expect(missing.position == 11 && missing.message.hasPrefix("no such column: nope"), "\(missing)")
        }
    }

    @Test func aTokenThatOnlyReadsCannotWrite() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(token: FakeLibSQL.full)), session = try await libSQL.connect(token: FakeLibSQL.reader)
        guard case .server(let error) = await failure({ _ = try await session.one("DELETE FROM orders") }) else { Issue.record("no error"); return }
        #expect(error.isForbidden)
        #expect(try libSQL.engine.texts("SELECT count(*) FROM orders") == ["3"])
    }

    // MARK: Writing

    @Test func aTransactionGoesFromOneCallToTheNext() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect()
        let first = try await session.execute("BEGIN; UPDATE orders SET total = 0 WHERE id < 3", options: ExecuteOptions())
        #expect(first.map(\.affectedRows) == [nil, 2] && first[1].notices.first?.hasPrefix("A transaction is open.") == true)
        // A misspelled read does not cost the transaction, and neither does a long one.
        #expect(await failure { _ = try await session.one("SELEC 1") } != nil)
        #expect(await failure { _ = try await session.one("SELECT nope FROM orders") } != nil)
        #expect(try await session.one("SELECT total FROM orders ORDER BY id", rowLimit: 1).rows == [[.double(0)]])
        #expect(try libSQL.engine.texts("SELECT total FROM orders") == ["9.5", "20.0", "0.1"])
        #expect(await failure { try await session.apply(ChangeSet(object: ObjectRef(name: "orders"), columns: [], changes: [])) } == nil)
        #expect(try await session.one("COMMIT").notices.isEmpty)
        #expect(try libSQL.engine.texts("SELECT total FROM orders") == ["0.0", "0.0", "0.1"])
        #expect(await eventually { libSQL.openStreams == 0 })
    }

    @Test func aTransactionThatTheServerEndedIsLost() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect()
        _ = try await session.one("BEGIN; DELETE FROM orders")
        libSQL.change { $0.longestTransaction = 0 }
        #expect(await failure { _ = try await session.one("COMMIT") } == .connection("The server ended the transaction, which was idle or took too long. Nothing of it was saved."))
        libSQL.change { $0.longestTransaction = .max }
        #expect(try await session.one("SELECT count(*) FROM orders").rows == [[.int(3)]])
    }

    /// Somebody else wanted to write. The stream goes on without the transaction, so the next change would be saved at once.
    @Test(arguments: ["SELECT * FROM orders", "UPDATE orders SET total = 2"]) func aTransactionThatTheServerTookAwayIsOver(_ next: String) async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect()
        _ = try await session.one("BEGIN; DELETE FROM orders WHERE id = 1")
        libSQL.change { $0.requestsUntilTimeout = next.hasPrefix("SELECT") ? 2 : 1 }
        guard case .server(let error) = await failure({ _ = try await session.one(next) }) else { Issue.record("no error"); return }
        #expect(error.code == "TRANSACTION_TIMEOUT" && error.message == "Transaction timed out. The open transaction was undone, so nothing of it was saved.")
        libSQL.change { $0.requestsUntilTimeout = .max }
        // It is known, and nobody has to find out with a COMMIT.
        #expect(await failure { _ = try await session.one("COMMIT") }?.localizedDescription.contains("no transaction is active") == true)
        #expect(try libSQL.engine.texts("SELECT count(*) || ' ' || max(total) FROM orders") == ["3 20.0"])
        #expect(await eventually { libSQL.openTransactions == 0 })
    }

    /// TX-1, also in a server that keeps nothing between requests.
    @Test(arguments: [false, true]) func inATransactionItIsAllOrNothing(isSyncServer: Bool) async throws {
        let libSQL = try await FakeLibSQL(rules: .init(isSyncServer: isSyncServer)), session = try await libSQL.connect(.agent(readOnly: false)), atomic = ExecuteOptions(isAtomic: true)
        #expect(await failure { _ = try await session.execute("DELETE FROM orders; INSERT INTO nope VALUES (1)", options: atomic) }?.localizedDescription.contains("nope") == true)
        #expect(await eventually { libSQL.openTransactions == 0 })
        #expect(try libSQL.engine.texts("SELECT count(*) FROM orders") == ["3"])
        #expect(await failure { _ = try await session.execute("DELETE FROM orders; COMMIT", options: atomic) }?.localizedDescription.hasSuffix("Nothing was run.") == true)
        let results = try await session.execute("DELETE FROM orders WHERE id = 1; SELECT count(*) FROM orders", options: atomic)
        #expect(results.last?.rows == [[.int(2)]] && results.count == 2)
        #expect(try libSQL.engine.texts("SELECT count(*) FROM orders") == ["2"])
        #expect(await eventually { libSQL.openTransactions == 0 })
    }

    @Test func anAgentLeavesNoTransactionOpen() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(.agent(readOnly: false))
        #expect(await failure { _ = try await session.one("BEGIN; DELETE FROM orders") }?.localizedDescription.contains("It was rolled back") == true)
        #expect(await eventually { libSQL.openTransactions == 0 })
        #expect(try libSQL.engine.texts("SELECT count(*) FROM orders") == ["3"])
        #expect(try await session.one("DELETE FROM orders WHERE id = 1").affectedRows == 1)
    }

    @Test func closingUndoesWhatIsOpen() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect()
        _ = try await session.one("BEGIN; DELETE FROM orders")
        await session.close()
        #expect(libSQL.openStreams == 0)
        #expect(await !session.isAlive)
        #expect(await failure { _ = try await session.one("SELECT 1") } == .connection("The session is closed."))
    }

    @Test(arguments: [0, 1, 2]) func aChangeWithoutAnAnswerIsUnknown(_ way: Int) async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect(), before = libSQL.server.requests.count
        libSQL.change { $0.answer = { _, peer in
            switch way {
            case 0: peer.reset()
            case 1: try await peer.answer("upstream", status: 502)
            default: try await peer.answer(#"{"baton":null,"results":["#)
            }
            return true
        } }
        guard case .outcomeUnknown = await failure({ _ = try await session.one("UPDATE orders SET total = 1") }) else { Issue.record("it must be unknown"); return }
        #expect(libSQL.server.requests.count == before + 1)
        libSQL.change { $0.answer = { _, _ in try await Task.sleep(for: .seconds(30)); return true } }
        guard case .outcomeUnknown = await failure({ _ = try await session.one("UPDATE orders SET total = 1", timeout: .milliseconds(100)) }) else { Issue.record("it must be unknown"); return }
    }

    // MARK: Tables

    @Test func listsAndDescribesTheTables() async throws {
        let libSQL = try await FakeLibSQL(.shop + "CREATE TABLE libsql_vector_meta_shadow (a); "), session = try await libSQL.connect(.interactive(readOnly: true))
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["customers", "orders", "spent"])
        let structure = try await session.describe(ObjectRef(name: "orders"))
        #expect(structure.identityColumns == ["id"] && structure.foreignKeys.first?.target.name == "customers" && structure.indexes.count == 1)
        let rows = try await session.browse(BrowseRequest(object: ObjectRef(name: "customers"), filter: .raw("id > 1"), sort: [SortOrder(column: "name", ascending: false)], limit: 1))
        #expect(rows.rows == [[.int(3), .text("Eve"), .text("eve@example.com"), .int(4)]])
        #expect(try await session.count(ObjectRef(name: "orders"), filter: .none).value == 3)
    }

    // MARK: Editing

    @Test func savesTheChangesOfAReviewOrNone() async throws {
        let libSQL = try await FakeLibSQL(), session = try await libSQL.connect()
        let columns = try await session.describe(ObjectRef(name: "customers")).columns
        func changes(_ list: [RowChange]) -> ChangeSet { ChangeSet(object: ObjectRef(name: "customers"), columns: columns, changes: list) }
        try await session.apply(changes([.update(identity: ["id": .int(1)], values: ["name": .text("it's; --")]), .delete(identity: ["id": .int(3)]), .insert(values: ["name": .text("Zoé")])]))
        #expect(try libSQL.engine.texts("SELECT name FROM customers ORDER BY id") == ["it's; --", "Bob", "Zoé"])
        #expect(await failure { try await session.apply(changes([.delete(identity: ["id": .int(1)]), .delete(identity: ["id": .int(77)]), .delete(identity: ["id": .int(2)])])) }
            == .conflict("Change 2 of 3 matched 0 rows instead of one: the row changed or was deleted meanwhile. Nothing was changed."))
        guard case .server(let error) = await failure({ try await session.apply(changes([.delete(identity: ["id": .int(1)]), .insert(values: ["name": .null])])) }) else { Issue.record("no error"); return }
        #expect(error.code == "SQLITE_CONSTRAINT" && error.message.hasSuffix("Nothing was changed."))
        #expect(try libSQL.engine.texts("SELECT name FROM customers ORDER BY id") == ["it's; --", "Bob", "Zoé"])
        #expect(await eventually { libSQL.openStreams == 0 })
        libSQL.change { $0.answer = { _, peer in peer.reset(); return true } }
        guard case .outcomeUnknown = await failure({ try await session.apply(changes([.delete(identity: ["id": .int(1)])])) }) else { Issue.record("it must be unknown"); return }
    }

    @Test func rowsWithoutAKeyAreOnlyChangedInTheTableThatWasRead() async throws {
        let libSQL = try await FakeLibSQL("CREATE TABLE t (a); INSERT INTO t VALUES ('x'), ('y')"), session = try await libSQL.connect(), table = ObjectRef(name: "t")
        let changes = ChangeSet(object: table, columns: try await session.describe(table).columns, changes: [.update(identity: ["rowid": .int(2)], values: ["a": .text("z")])])
        #expect(await failure { try await session.apply(changes) } == RowGuard.otherTable)
        _ = try await session.browse(BrowseRequest(object: table))
        try await session.apply(changes)
        try libSQL.engine.script("CREATE TABLE n (a); INSERT INTO n SELECT a FROM t ORDER BY a DESC; DROP TABLE t; ALTER TABLE n RENAME TO t")
        #expect(await failure { try await session.apply(changes) } == RowGuard.otherTable)
        #expect(try libSQL.engine.texts("SELECT a FROM t") == ["z", "x"])
    }

    // MARK: A server without streams

    @Test func aSmallerServerWorksWithoutPromises() async throws {
        let libSQL = try await FakeLibSQL(rules: .init(isSyncServer: true))
        #expect(await failure { _ = try await libSQL.connect(.agent(readOnly: true)) }?.localizedDescription.contains("agents cannot use it with Read-only access") == true)
        let reader = try await libSQL.connect(.interactive(readOnly: true))
        #expect(await !reader.readOnlyGuarantee.isByServer)
        #expect(try await reader.one("SELECT name FROM customers", rowLimit: 2).rows == [[.text("Ada")], [.text("Bob")]])
        #expect(libSQL.statements.suffix(3) == ["BEGIN", "SELECT name FROM customers", "ROLLBACK"] && libSQL.engine.isAutocommit)
        #expect(await failure { _ = try await reader.one("SELECT nope") } != nil)
        #expect(libSQL.engine.isAutocommit)

        let session = try await libSQL.connect()
        #expect(await failure { _ = try await session.one("BEGIN; DELETE FROM orders") }?.localizedDescription.hasSuffix("Nothing was run.") == true)
        _ = try await session.one("DELETE FROM orders WHERE id = 1; DELETE FROM orders WHERE id = 2")
        #expect(try await session.listObjects(schema: nil).count == 3)
        let columns = try await session.describe(ObjectRef(name: "customers")).columns
        let changes = ChangeSet(object: ObjectRef(name: "customers"), columns: columns, changes: [.delete(identity: ["id": .int(3)]), .delete(identity: ["id": .int(9)])])
        guard case .conflict = await failure({ try await session.apply(changes) }) else { Issue.record("no conflict"); return }
        #expect(try libSQL.engine.texts("SELECT count(*) FROM customers") == ["3"] && libSQL.engine.isAutocommit)
    }
}
