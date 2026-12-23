import DBCore
import DBDemo
import Foundation
import SQLite3
import System
import Testing

private func service(_ kind: ServiceKind) -> ConnectionConfig { DemoData.services.first { $0.serviceKind == kind }! }

private func open(_ config: ConnectionConfig, _ purpose: SessionPurpose = .interactive(readOnly: false), behavior: DemoBehavior = DemoBehavior()) async throws -> any DatabaseSession {
    try await DemoSessionProvider(behavior: behavior).openSession(for: config, purpose: purpose)
}

private func run(_ text: String, on session: any DatabaseSession) async throws -> ResultSet {
    try #require(try await session.execute(text, options: ExecuteOptions()).last)
}

/// Files, D1, Turso and BigQuery (D12), each one as its driver behaves.
@Suite("Demo services", .timeLimit(.minutes(1)))
struct ServiceTests {
    @Test func eachOneSaysWhatItIs() async throws {
        let products: [(ServiceKind, String)] = [(.sqlite, "SQLite 3.54.0"), (.d1, "Cloudflare D1 API v4"), (.turso, "libSQL 0.24.33"), (.bigquery, "BigQuery API v2")]
        #expect(Set(DemoData.services.map(\.serviceKind)) == Set(products.map(\.0)))
        for (kind, name) in products {
            let session = try await open(service(kind)), info = await session.serverInfo
            #expect("\(info.product) \(info.version)" == name)
            #expect(await session.currentDatabase == nil)
            #expect(try await session.listDatabases().isEmpty)
            #expect(await failure { try await session.useDatabase("other") }?.isUnsupported == true)
            #expect(try await session.listObjects(schema: nil).contains { $0.ref.name == "orders" })
            #expect(await session.readOnlyGuarantee == .unchecked)
        }
    }

    /// D14: with a token of the user, D1 and Turso could make the changes that the app stops.
    @Test func onlyWhatWasCheckedIsGuaranteedByTheServer() async throws {
        for (kind, isByServer) in [(ServiceKind.sqlite, true), (.d1, false), (.turso, false), (.bigquery, true)] {
            #expect(await (try open(service(kind), .interactive(readOnly: true))).readOnlyGuarantee.isByServer == isByServer)
        }
        // These agents have a token of their own (D13).
        #expect(await (try open(service(.d1), .agent(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try open(DemoData.connections[0], .agent(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try open(DemoData.connections[9], .agent(readOnly: true))).readOnlyGuarantee == .unchecked)
    }

    // MARK: Rows read (D1-4)

    @Test func d1SaysHowManyRowsItRead() async throws {
        let session = try await open(service(.d1)), orders = ObjectRef(name: "orders")
        #expect(try await run("SELECT * FROM orders LIMIT 10", on: session).rowsRead == 10)
        #expect(try await run("SELECT count(*) FROM orders", on: session).rowsRead == 420)
        #expect(try await run("SELECT status, count(*) FROM orders GROUP BY status", on: session).rowsRead == 420)
        #expect(try await run("SELECT 1", on: session).rowsRead == 0)
        // The rows before a page are read too, and an order needs all of them.
        #expect(try await session.browse(BrowseRequest(object: orders, offset: 50, limit: 25)).rowsRead == 75)
        #expect(try await session.browse(BrowseRequest(object: orders, sort: [SortOrder(column: "total")], limit: 25)).rowsRead == 420)
    }

    @Test func theOthersDoNotCountThem() async throws {
        let turso = try await open(service(.turso))
        #expect(try await run("SELECT * FROM orders", on: turso).rowsRead == nil)
        #expect(try await run("DELETE FROM orders WHERE id = 1", on: turso).rowsRead == 1)
        for config in [service(.sqlite), service(.bigquery), DemoData.connections[0]] {
            #expect(try await run("SELECT * FROM orders", on: try await open(config)).rowsRead == nil)
        }
    }

    // MARK: SQLite

    @Test func d1HasNoTransactions() async throws {
        for text in ["BEGIN", "DELETE FROM users; COMMIT"] {
            let error = await failure { _ = try await run(text, on: try await open(service(.d1))) }
            #expect(error?.localizedDescription.hasPrefix("D1 has no transactions") == true)
        }
        #expect(try await run("BEGIN", on: try await open(service(.turso))).commandTag == "OK")
    }

    @Test func valuesAreTheOnesThatSQLiteHas() async throws {
        let session = try await open(service(.sqlite)), users = ObjectRef(name: "users")
        let structure = try await session.describe(users), types = Dictionary(uniqueKeysWithValues: structure.columns.map { ($0.name, $0.typeName) })
        #expect(types["is_active"] == "BOOLEAN" && types["created_at"] == "DATETIME" && types["email"] == "VARCHAR(255)" && types["id"] == "INTEGER")
        #expect(structure.identityColumns == ["id"] && structure.columns.allSatisfy { $0.enumValues.isEmpty })
        #expect(structure.ddl?.hasPrefix("CREATE TABLE \"users\" (\n  \"id\" INTEGER PRIMARY KEY,") == true)
        let rows = try await session.browse(BrowseRequest(object: users))
        #expect(try Set(rows.values("is_active")) == [.int(0), .int(1)])
        guard case .text? = try rows.values("created_at").first else { return #expect(Bool(false)) }
        guard case .double? = try await session.browse(BrowseRequest(object: ObjectRef(name: "orders"))).values("total").first else { return #expect(Bool(false)) }
        #expect(try await session.browse(BrowseRequest(object: users, filter: .conditions([FilterCondition(column: "is_active", value: "1")], matchAll: true))).rows.count > 100)
    }

    @Test(arguments: [ServiceKind.sqlite, .d1, .turso]) func rowsAreEdited(kind: ServiceKind) async throws {
        let session = try await open(service(kind)), users = ObjectRef(name: "users"), columns = try await session.describe(users).columns
        try await session.apply(ChangeSet(object: users, columns: columns, changes: [
            .update(identity: ["id": .int(3)], values: ["full_name": .text("Ada")]), .insert(values: ["email": .text("new@example.com"), "full_name": .text("New")]),
        ]))
        let rows = try await session.browse(BrowseRequest(object: users))
        #expect(try rows.texts("full_name")[2] == "Ada" && rows.values("is_active").last == .int(1) && rows.rows.count == 141)
        func change(_ values: [String: DBValue]) async -> DBError? {
            await failure { try await session.apply(ChangeSet(object: users, columns: columns, changes: [.update(identity: ["id": .int(4)], values: values)])) }
        }
        #expect(serverCode(await change(["email": .text("new@example.com")])) == "SQLITE_CONSTRAINT_UNIQUE")
        #expect(await change(["email": .null])?.localizedDescription.contains("NOT NULL constraint failed: users.email") == true)
        let reader = try await open(service(kind), .agent(readOnly: true))
        #expect(await failure { _ = try await run("DELETE FROM users", on: reader) } == .unsupported("This session is read-only, and the statement changes the database."))
    }

    @Test func statementsAreTheOnesOfSQLite() async throws {
        let session = try await open(service(.sqlite))
        #expect(try await run("SELECT sqlite_version()", on: session).rows == [[.text("SQLite 3.54.0")]])
        #expect(try await run("EXPLAIN QUERY PLAN SELECT * FROM orders", on: session).columns.map(\.name) == ["id", "parent", "notused", "detail"])
        guard case .server(let missing)? = await failure({ _ = try await run("SELECT * FROM nope", on: session) }) else { return #expect(Bool(false)) }
        #expect(missing.message == "no such table: nope" && missing.position == 14)
        #expect(await failure { _ = try await run("SHOW TABLES", on: session) }?.localizedDescription.contains("near \"SHOW\": syntax error") == true)
    }

    /// The demo writes SQL that a real library takes.
    @Test func aRealSQLiteReadsTheDump() async throws {
        let path = "\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/demo-\(UUID().uuidString).sql", provider = DemoDumpProvider()
        let file = try FileDescriptor.open(FilePath(path), .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        defer { try? file.close(); unlink(path) }
        for kind in [ServiceKind.sqlite, .d1, .turso] {
            #expect(await provider.availability(of: .sqliteDatabase, for: service(kind)) == (kind == .sqlite ? .available : .unavailable("\(kind.displayName) does not use this format.")))
        }
        let report = try await provider.dump(DumpRequest(format: .sql), of: service(.d1), to: file) { _ in }
        var handle: OpaquePointer?, statement: OpaquePointer?
        try #require(sqlite3_open(":memory:", &handle) == SQLITE_OK)
        defer { sqlite3_close_v2(handle) }
        #expect(sqlite3_exec(handle, try String(contentsOfFile: path, encoding: .utf8), nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(handle)))")
        let query = "SELECT (SELECT count(*) FROM users) + (SELECT count(*) FROM products) + (SELECT count(*) FROM orders) + (SELECT count(*) FROM order_items), (SELECT count(*) FROM order_summaries), (SELECT count(*) FROM pragma_foreign_key_check)"
        try #require(sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK && sqlite3_step(statement) == SQLITE_ROW)
        #expect(Int(sqlite3_column_int64(statement, 0)) == report.items && sqlite3_column_int64(statement, 1) == 420 && sqlite3_column_int64(statement, 2) == 0)
        sqlite3_finalize(statement)
        #expect(await failure { _ = try await provider.dump(DumpRequest(format: .sqliteDatabase, content: .dataOnly), of: service(.sqlite), to: file) { _ in } }?.isUnsupported == true)
    }
}

/// BigQuery says what a statement costs before it runs (BQ-2).
@Suite("Demo BigQuery", .timeLimit(.minutes(1)))
struct WarehouseTests {
    private static let europe = DemoData.services[3], unitedStates = DemoData.services[4]
    private static let orders = ObjectRef(schema: "shop", name: "orders"), view = ObjectRef(schema: "shop", name: "order_summaries", kind: .view)

    private func estimate(_ text: String, _ config: ConnectionConfig = unitedStates, _ purpose: SessionPurpose = .interactive(readOnly: false), behavior: DemoBehavior = DemoBehavior()) async throws -> QueryEstimate {
        let session = try await open(config, purpose, behavior: behavior)
        return try await #require(session as? any QueryEstimating).estimate(text)
    }

    @Test func onlyBigQueryEstimates() async throws {
        for config in DemoData.connections + DemoData.services { #expect(try await (open(config) is any QueryEstimating) == (config.engine == .bigquery)) }
    }

    @Test func thePriceOfTheUnitedStatesIsKnown() async throws {
        let whole = try await estimate("SELECT * FROM orders"), some = try await estimate("SELECT status, total FROM `example-us.shop.orders` LIMIT 1")
        guard case .atMost(let all) = whole.scan, case .atMost(let part) = some.scan else { return #expect(Bool(false)) }
        // Only the columns that it names, and a LIMIT changes nothing.
        #expect(all == 5 * part && all > 1 << 30)
        let cost = try #require(whole.cost)
        #expect(cost.currency == "USD" && cost.amount > 0.01 && cost.amount < 0.1 && whole.warnings.isEmpty)
        #expect(whole.billingProject == "example-billing" && whole.region == "US" && whole.kind == .read && whole.statementType == "SELECT")
        #expect(try await estimate("SELECT * FROM shop.order_summaries").cost.map { $0.amount > cost.amount } == true)
    }

    @Test func theCostCanBeUnknown() async throws {
        let europe = try await estimate("SELECT * FROM orders", Self.europe)
        #expect(europe.cost == nil && europe.region == "EU" && europe.billingProject == "example-project")
        #expect(europe.warnings.map(\.message) == ["This app does not know the price of EU. In the United States it would be about $0.02."])
        let script = try await estimate("DECLARE x INT64; SELECT * FROM orders")
        guard case .atLeast = script.scan else { return #expect(Bool(false)) }
        #expect(script.cost == nil && script.kind == .unknown && script.statementType == "SCRIPT" && script.warnings.count == 1)
        #expect(try await estimate("SELECT count(*) FROM orders") == QueryEstimate(billingProject: "example-billing", region: "US", kind: .read, statementType: "SELECT"))
        #expect(try await estimate("DELETE FROM orders WHERE total = 0").kind == .write)
    }

    @Test func theDemoCanSayAnything() async throws {
        for expected in [DemoData.estimateWithCost, DemoData.estimateWithoutCost] {
            #expect(try await estimate("SELECT 1", behavior: DemoBehavior(estimate: expected)) == expected)
        }
        #expect(DemoData.estimateWithCost.cost != nil && DemoData.estimateWithoutCost.cost == nil)
        let slow = DemoBehavior(failures: [.estimate: .timeout("No answer.")])
        #expect(await failure { _ = try await estimate("SELECT 1", behavior: slow) } == .timeout("No answer."))
    }

    @Test func mistakesAreFoundWithoutRunning() async throws {
        guard case .server(let missing)? = await failure({ _ = try await estimate("SELECT * FROM shop.nope") }) else { return #expect(Bool(false)) }
        #expect(missing.code == "notFound" && missing.position == 14)
        #expect(serverCode(await failure { _ = try await estimate("SELEC 1") }) == "invalidQuery")
        #expect(try await estimate("WITH recent AS (SELECT * FROM orders) SELECT * FROM recent").kind == .read)
        for text in ["", ";", "SELECT * FROM", String(repeating: "from ", count: 20_000), String(repeating: "a", count: 200_000)] { _ = await failure { _ = try await estimate(text) } }
    }

    @Test func aQueryOverTheLimitDoesNotRun() async throws {
        var config = Self.unitedStates
        config.limits = nil
        let session = try await open(config)
        #expect(try await estimate("SELECT * FROM orders", config).warnings.map(\.message) == ["It can read more than the limit of this connection, which is 1 GiB. BigQuery refuses it then."])
        guard case .server(let error)? = await failure({ _ = try await run("SELECT * FROM orders", on: session) }) else { return #expect(Bool(false)) }
        #expect(error.code == "bytesBilledLimitExceeded" && error.hint?.contains("1 GiB at most") == true)
        let result = try await run("SELECT status FROM orders", on: session)
        #expect(!result.rows.isEmpty && result.notices.last?.hasPrefix("BigQuery read ") == true)
    }

    @Test func readOnlyAndAgentsRunLess() async throws {
        let reader = try await open(Self.europe, .agent(readOnly: true)), writer = try await open(Self.europe, .agent(readOnly: false))
        #expect(await failure { _ = try await run("DELETE FROM orders WHERE true", on: reader) } == .unsupported("This session only reads, and BigQuery calls this DELETE, so it was not run."))
        #expect(await failure { _ = try await run("DROP TABLE orders", on: writer) }?.localizedDescription.contains("BigQuery calls this DROP TABLE") == true)
        #expect(await failure { _ = try await run("SELECT 1; SELECT 2", on: writer) }?.isUnsupported == true)
        #expect(try await run("UPDATE orders SET notes = '' WHERE id = 1", on: writer).affectedRows == 1)
        #expect(try await run("SELECT * FROM shop.users LIMIT 3", on: reader).rows.count == 3)
        #expect(await failure { _ = try await reader.browse(BrowseRequest(object: Self.view)) } == .unsupported("A view needs a query, which costs money. Send the query itself."))
    }

    /// BQ-5
    @Test func whatCostsMoneySaysItFirst() async throws {
        let session = try await open(Self.unitedStates)
        #expect(try await session.browse(BrowseRequest(object: Self.orders, limit: 30)).rows.count == 30)
        #expect(try await session.count(Self.orders, filter: .none) == RowCount(value: 420, isEstimate: false))
        let sorted = BrowseRequest(object: Self.orders, sort: [SortOrder(column: "total")], limit: 30)
        for (request, subject) in [(BrowseRequest(object: Self.view), "A view"), (sorted, "An order")] {
            let message = await failure { _ = try await session.browse(request) }?.localizedDescription ?? ""
            #expect(message.hasPrefix("\(subject) needs a query, and BigQuery charges for it. It reads ") && message.contains("about $0.0") && message.hasSuffix("ask for it again to run it."), "\(message)")
            #expect(try await !session.browse(request).rows.isEmpty)
        }
        // The other pages come from the same query.
        #expect(try await session.browse(BrowseRequest(object: Self.view, offset: 300)).rows.count == 120)
        #expect(await failure { _ = try await session.count(Self.view, filter: .none) }?.isUnsupported == true)
        #expect(try await session.count(Self.view, filter: .none).value == 420)
    }

    /// BQ-6
    @Test func itsTablesAreNotEdited() async throws {
        let session = try await open(Self.unitedStates), structure = try await session.describe(Self.orders)
        #expect(structure.identityColumns.isEmpty && structure.columns.allSatisfy { !$0.isPrimaryKey } && structure.ddl == nil)
        #expect(structure.indexes.map(\.name) == ["partitions", "clustering", "primary key"] && structure.columns.first?.typeName == "INT64")
        #expect(try await session.describe(Self.view).ddl?.contains("FROM shop.orders o") == true)
        let change = ChangeSet(object: Self.orders, columns: structure.columns, changes: [.delete(identity: ["id": .int(1)])])
        #expect(await failure { _ = try await session.preview(change) }?.isUnsupported == true)
        #expect(await failure { try await session.apply(change) }?.isUnsupported == true)
        #expect(try await session.listSchemas() == ["analytics", "shop"])
    }
}
