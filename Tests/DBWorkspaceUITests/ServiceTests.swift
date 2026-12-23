import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

enum Services {
    static let bigQuery = ConnectionService.bigQuery(BigQueryProject(project: "acme-analytics", dataset: "public", location: "US", billingProject: "acme-billing"))
    static let file = ConnectionService.file(SQLiteFile(path: "/Users/ada/Library/Application Support/Notes/notes.db"))
    static let d1 = ConnectionService.d1(D1Database(accountID: "0123456789abcdef0123456789abcdef", databaseID: "5f1c9a52-7d0e-4c39-9c3a-6b1f1f5f0a11"))
    static let raised = QueryLimits(bytesPerQuery: 100 << 30)
    static let offer = offer(for: "A filter")
    static func offer(for subject: String) -> DBError {
        .unsupported("\(subject) needs a query, and BigQuery charges for it. It reads 3.8 GiB at most, about $0.02 at the on-demand price, billed to “acme-billing”, in US. Nothing ran yet: ask for it again to run it.")
    }
}

/// What the interactive queries of BigQuery cost, before they run (BQ-2, BQ-3).
@MainActor
struct RunCostTests {
    private static let gibibyte = QueryLimits.defaultBytesPerQuery
    private nonisolated static func estimate(_ scan: QueryEstimate.Scan, cost: Decimal? = nil, kind: StatementKind = .read, cautions: String...) -> QueryEstimate {
        QueryEstimate(scan: scan, cost: cost.map { .init(amount: $0) }, billingProject: "acme-billing", region: "US", kind: kind, warnings: cautions.map { StatementWarning(severity: .caution, message: $0) })
    }

    private func fixture(limits: QueryLimits? = Services.raised, safeMode: SafeMode = .off, _ estimates: [String: QueryEstimate] = [:]) throws -> Fixture {
        let server = FakeServer([.users()])
        server.state.withLock { $0.estimates = estimates }
        return try Fixture(server, Services.bigQuery, safeMode: safeMode, limits: limits)
    }

    @Test func aSmallQueryRunsAtOnce() async throws {
        let fixture = try fixture(["SELECT * FROM users": Self.estimate(.atMost(Self.gibibyte), cost: 0.006)])
        let query = try await fixture.query("SELECT * FROM users")
        try await fixture.run(query)
        #expect(query.confirmation == nil && query.results.map(\.outcome) == [.finished])
        #expect(fixture.server.state.withLock(\.estimated) == ["SELECT * FROM users"])
    }

    @Test func aLargeQueryAsksWithItsCost() async throws {
        let fixture = try fixture(["SELECT * FROM users": Self.estimate(.atMost(12 * Self.gibibyte), cost: 0.0732)])
        let query = try await fixture.query("SELECT * FROM users")
        query.runAll()
        try await until { query.confirmation != nil }
        #expect(query.confirmation?.reasons == ["It reads up to 12 GiB, about $0.07 at the on-demand price, billed to “acme-billing” in US."])
        #expect(query.confirmation?.title == "Run this statement?" && fixture.server.calls(.execute) == 0)
        query.confirm()
        try await query.settled()
        #expect(fixture.server.calls(.execute) == 1 && query.results.map(\.outcome) == [.finished])
    }

    @Test func moreThanTheLimitIsRefusedWithoutSendingIt() async throws {
        let fixture = try fixture(limits: nil, ["SELECT * FROM users": Self.estimate(.atMost(3 * Self.gibibyte), cost: 0.02)])
        let query = try await fixture.query("SELECT * FROM users")
        try await fixture.run(query)
        #expect(query.refusal?.message == "It reads 3 GiB, and this connection allows 1 GiB for each query.")
        #expect(query.confirmation == nil && fixture.server.calls(.execute) == 0)
    }

    /// Of several statements, the one that is too large.
    @Test func theOneOverTheLimitIsNamed() async throws {
        let fixture = try fixture(limits: nil, ["SELECT 2": Self.estimate(.atMost(Self.gibibyte + 1))])
        let query = try await fixture.query("SELECT 1; SELECT 2; SELECT 3")
        try await fixture.run(query)
        #expect(query.refusal?.message == "It reads a bit more than 1 GiB, and this connection allows 1 GiB for each query.")
        #expect(query.refusal?.detail?.contains("“SELECT 2”") == true && query.refusal?.detail?.contains("SELECT 3") == false && query.marker?.offset == 10)
        // Its settings can change that. The ones of the safe mode are there to stop the user.
        #expect(query.refusal?.isOverLimit == true)
        let readOnly = try self.fixture(safeMode: .readOnly), other = try await readOnly.query("DELETE FROM users WHERE id = 1")
        try await readOnly.run(other)
        #expect(other.refusal?.isOverLimit == false)
    }

    /// The question of the safe mode and the one of the cost are one.
    @Test func thereIsOneQuestion() async throws {
        let text = "UPDATE users SET role = 'x' WHERE id = 1"
        let fixture = try fixture(safeMode: .confirmWrites, [text: Self.estimate(.atMost(2 * Self.gibibyte), kind: .write)])
        let query = try await fixture.query(text)
        query.runAll()
        try await until { query.confirmation != nil }
        #expect(query.confirmation?.reasons == ["This connection asks before every write.", "It reads up to 2 GiB, cost unknown, billed to “acme-billing” in US."])
    }

    /// A read-only connection does not even ask the service.
    @Test func whatTheRulesRefuseIsNotPriced() async throws {
        let fixture = try fixture(safeMode: .readOnly)
        let query = try await fixture.query("DELETE FROM users WHERE id = 1")
        try await fixture.run(query)
        #expect(query.refusal != nil && fixture.server.calls(.estimate) == 0)
    }

    /// It has the reason and the place, and costs nothing.
    @Test func aStatementThatTheServiceRefusesRunsToSayWhy() async throws {
        let fixture = try fixture()
        fixture.server.fail(.estimate, .server(ServerError(message: "Unrecognized name: nope", code: "invalidQuery")))
        let query = try await fixture.query("SELECT * FROM nope")
        try await fixture.run(query)
        guard case .failed(let failure)? = query.results.first?.outcome else { throw Failure("It failed.") }
        #expect(query.confirmation == nil && failure.message.contains("nope"))
    }

    @Test func aTrialThatFailsIsNotFree() async throws {
        let fixture = try fixture()
        fixture.server.fail(.estimate, .timeout("Google did not answer in time."))
        let query = try await fixture.query("SELECT * FROM users")
        query.runAll()
        try await until { query.confirmation != nil }
        #expect(query.confirmation?.reasons == ["It reads up to 100 GiB, cost unknown."])
    }

    /// Too many requests, or a service that is down, say nothing about the statement. The usual limit is not enough either: it does not cover what a view spends in a model.
    @Test(arguments: ["backendError", "rateLimitExceeded", "quotaExceeded", "tableUnavailable", "somethingNew", nil], [nil, QueryLimits(bytesPerQuery: 1 << 40)])
    func aTrialThatTheServiceCouldNotDoIsNotFree(_ code: String?, _ limits: QueryLimits?) async throws {
        let fixture = try fixture(limits: limits)
        fixture.server.fail(.estimate, .server(ServerError(message: "Exceeded rate limits", code: code)))
        let query = try await fixture.query("SELECT * FROM users")
        query.runAll()
        try await until { query.confirmation != nil }
        #expect(query.confirmation?.reasons == ["It reads up to \(limits == nil ? "1 GiB" : "1 TiB"), cost unknown."] && fixture.server.calls(.execute) == 0)
    }

    /// It may need what the first one makes, so nobody knows what it does.
    @Test func aLaterStatementThatIsRefusedIsNotFree() async throws {
        let fixture = try fixture(limits: nil), refusal = DBError.server(ServerError(message: "Not found: Table t", code: "notFound"))
        fixture.server.fail(.estimate, refusal, refusal)
        let query = try await fixture.query("SELECT 1; SELECT * FROM t")
        query.runAll()
        try await until { query.confirmation != nil }
        #expect(query.confirmation?.reasons == ["Together they read up to 1 GiB, cost unknown."] && fixture.server.calls(.execute) == 0)
    }

    @Test func stoppingTheTrialRunsNothing() async throws {
        let fixture = try fixture(), gate = fixture.server.hold(.estimate)
        let query = try await fixture.query("SELECT * FROM users")
        query.runAll()
        try await until { query.isEstimating && fixture.server.calls(.estimate) == 1 }
        #expect(query.canPerform(.stop))
        query.stop()
        gate.open()
        try await query.settled()
        #expect(fixture.server.calls(.execute) == 0 && query.confirmation == nil && !query.isEstimating)
    }

    /// It pays for the whole statement again.
    @Test func showingMoreRowsAsksAgain() async throws {
        let server = FakeServer([.users(40)])
        server.state.withLock { $0.estimates["SELECT * FROM users"] = Self.estimate(.atMost(12 << 30), cost: 0.0732) }
        let fixture = try Fixture(server, Services.bigQuery, rowsPerPage: 10, limits: Services.raised), query = try await fixture.query("SELECT * FROM users")
        query.runAll()
        try await until { query.confirmation != nil }
        query.confirm()
        try await query.settled()
        #expect(query.selectedResult?.set.rows.count == 10)
        query.loadMore()
        try await until { query.confirmation != nil }
        #expect(query.confirmation?.title == "Run it again?" && server.calls(.execute) == 1)
        query.confirm()
        try await query.settled()
        #expect(query.selectedResult?.set.rows.count == 40 && server.calls(.execute) == 2 && query.results.count == 1)
    }

    @Test func otherServicesAreNotAsked() async throws {
        for fixture in [try Fixture(), try Fixture(FakeServer(), Services.d1)] {
            let query = try await fixture.query("SELECT * FROM users")
            try await fixture.run(query)
            #expect(fixture.server.calls(.estimate) == 0 && query.results.map(\.outcome) == [.finished])
        }
    }

    // MARK: The rule

    @Test func whatDecidesIsTheMostThatItCanCost() {
        func cost(_ estimates: QueryEstimate?..., limit: Int64 = 100 << 30) -> SafeModeGate { RunCost(estimates: estimates, limit: limit).decision }
        // `SELECT 1`, and a table that is only created, whose warning says nothing about its cost.
        #expect(cost(Self.estimate(.unknown)) == .allowed)
        #expect(cost(QueryEstimate(scan: .unknown, kind: .schemaChange, warnings: [StatementWarning(severity: .info, message: "BigQuery cannot tell in advance everything that this reads and does.")])) == .allowed)
        // One that is made from a view that calls a model.
        #expect(cost(Self.estimate(.atMost(5 << 20), kind: .schemaChange, cautions: "The view “a.b.c” calls AI.GENERATE(), which sends data to a model.")) != .allowed)
        #expect(cost(Self.estimate(.unknown, cautions: "It reads data that is not in BigQuery."))
            == .needsConfirmation(["Nobody knows how much it reads, cost unknown, billed to “acme-billing” in US.", "It reads data that is not in BigQuery."]))
        // A view that sends its rows to a model: how much it reads says nothing about what that costs.
        #expect(cost(Self.estimate(.atMost(5 << 20), cautions: "The view “a.b.c” calls AI.GENERATE(), which sends data to a model."))
            == .needsConfirmation(["It reads up to 5 MiB, cost unknown, billed to “acme-billing” in US.", "The view “a.b.c” calls AI.GENERATE(), which sends data to a model."]))
        #expect(cost(Self.estimate(.atMost(5 << 20))) == .allowed, "a region without a known price is not a doubt")
        // The limit is not of what a view spends in a model.
        #expect(cost(nil, limit: 1 << 30) == .needsConfirmation(["It reads up to 1 GiB, cost unknown."]))
        #expect(cost(Self.estimate(.atLeast(1 << 20)), limit: 1 << 30) == .allowed && cost(Self.estimate(.atLeast(1 << 20))) == .needsConfirmation(["It reads up to 100 GiB, cost unknown, billed to “acme-billing” in US."]))
        #expect(cost(nil) == .needsConfirmation(["It reads up to 100 GiB, cost unknown."]))
        #expect(cost(Self.estimate(.atMost(700 << 20), cost: 0.004), Self.estimate(.atMost(700 << 20), cost: 0.004))
            == .needsConfirmation(["Together they read up to 1.4 GiB, less than one cent, billed to “acme-billing” in US."]))
        #expect(cost(Self.estimate(.atMost(.max)), Self.estimate(.atMost(.max)), limit: .max) != .allowed)
        if case .refused = cost(Self.estimate(.atLeast(200 << 30))) {} else { Issue.record("BigQuery would refuse it") }
    }
}

/// Windows without a server behind them.
@MainActor
struct ServiceWindowTests {
    // MARK: Counts and rows that cost money

    @Test(arguments: [Services.d1, .libSQL, Services.bigQuery]) func nothingIsCountedByItself(_ service: ConnectionService) async throws {
        let fixture = try Fixture(FakeServer([.users(30)]), service, rowsPerPage: 10), table = try await fixture.open()
        #expect(fixture.server.calls(.count) == 0 && table.total == .unknown && table.offersCount && table.rowsText == "1–10 rows")
        fixture.workspace.perform(.refresh)
        try await until { !table.isLoading }
        #expect(fixture.server.calls(.count) == 0)
        #expect(fixture.workspace.canPerform(.countRows))
        fixture.workspace.perform(.countRows)
        try await until { table.total != .counting }
        #expect(table.total == .known(RowCount(value: 30, isEstimate: false)) && fixture.server.calls(.count) == 1 && !table.offersCount)
    }

    /// ATL-3: only the server knows that it is Data Federation.
    @Test func aServerCanSayThatItCharges() async throws {
        let server = FakeServer([.users(30)])
        server.state.withLock { $0.chargesForReading = true }
        let fixture = try Fixture(server, engine: .mongodb, rowsPerPage: 10), table = try await fixture.open()
        #expect(server.calls(.count) == 0 && table.offersCount && fixture.workspace.canPerform(.countRows))
        #expect(table.makeExport()?.costNote?.hasSuffix(" charges for reading them.") == true)
        fixture.workspace.perform(.countRows)
        try await until { table.total != .counting }
        #expect(table.total == .known(RowCount(value: 30, isEstimate: false)))
    }

    @Test func aServerCountsAsAlways() async throws {
        for fixture in [try Fixture(FakeServer([.users(30)]), rowsPerPage: 10), try Fixture(FakeServer([.users(30)]), Services.file, rowsPerPage: 10)] {
            let table = try await fixture.open()
            #expect(table.total == .known(RowCount(value: 30, isEstimate: false)) && !table.offersCount && !fixture.workspace.canPerform(.countRows))
        }
    }

    @Test func aPageThatHasAllTheRowsNeedsNoCount() async throws {
        let table = try await Fixture(FakeServer([.users(4)]), Services.d1).open()
        #expect(table.total == .known(RowCount(value: 4, isEstimate: false)) && !table.offersCount)
    }

    @Test func aCountThatCostsMoneyAsksFirst() async throws {
        let fixture = try Fixture(FakeServer([.users(30)]), Services.bigQuery, rowsPerPage: 10), table = try await fixture.open()
        fixture.server.fail(.count, Services.offer)
        table.countRows()
        try await until { table.countOffer != nil }
        #expect(table.countOffer?.message.hasSuffix("billed to “acme-billing”, in US.") == true && table.alert == nil && table.total == .unknown)
        table.countRows()
        try await until { table.total != .counting }
        #expect(table.total == .known(RowCount(value: 30, isEstimate: false)))
    }

    @Test func aCountThatFailsSaysWhy() async throws {
        let fixture = try Fixture(FakeServer([.users(30)]), Services.d1, rowsPerPage: 10), table = try await fixture.open()
        fixture.server.fail(.count, .server(ServerError(message: "too slow")))
        table.countRows()
        try await until { table.alert != nil }
        #expect(table.alert?.message == "Could not count the rows" && table.total == .unknown && table.countOffer == nil)
    }

    /// Opening it is not a yes, not even the second time.
    @Test func aViewOfBigQueryWaitsForTheUser() async throws {
        let fixture = try Fixture(FakeServer([.view(), .users()]), Services.bigQuery), view = try await fixture.open("active_users")
        try await until { view.structure.value != nil }
        await settle()
        #expect(fixture.server.calls(.browse) == 0 && view.waitsForConsent && view.page == nil && view.structure.value != nil)
        fixture.server.fail(.browse, Services.offer)
        view.loadRows()
        try await until { view.rowsOffer != nil }
        #expect(view.failure != nil && fixture.server.calls(.browse) == 1)
        view.retry()
        try await until { view.page != nil }
        #expect(fixture.server.calls(.browse) == 2)
    }

    @Test func aFilterThatCostsMoneyKeepsTheRows() async throws {
        let fixture = try Fixture(FakeServer(), Services.bigQuery), table = try await fixture.open()
        fixture.server.fail(.browse, Services.offer)
        table.sort(by: [SortOrder(column: "id")])
        try await until { !table.isLoading }
        #expect(table.rowsOffer != nil && table.page != nil)
        table.dismissFailure()
        #expect(table.rowsOffer == nil && fixture.server.calls(.browse) == 2)
    }

    @Test func onlyTheOfferOfTheDriverIsAnOffer() throws {
        let bigQuery = try Fixture(FakeServer(), Services.bigQuery).workspace.connection, server = try Fixture().workspace.connection
        #expect(CostOffer(Failure(Services.offer), on: bigQuery) != nil)
        #expect(CostOffer(Failure(Services.offer), on: server) == nil)
        #expect(CostOffer(Failure("Not found: Table"), on: bigQuery) == nil)
    }

    @Test func theRowsReadAreInTheStatus() async throws {
        let server = FakeServer()
        server.state.withLock { $0.rowsRead = 12_345 }
        let table = try await Fixture(server, Services.d1).open()
        #expect(table.page?.result.readText == "\(12_345.formatted()) rows read")
        #expect(ResultSet().readText == nil && ResultSet(rowsRead: 1).readText == "1 row read" && ResultSet(rowsRead: -4).readText == "0 rows read")
    }

    @Test func exportingEverythingSaysThatItCosts() async throws {
        let table = try await Fixture(FakeServer([.users(30)]), Services.d1, rowsPerPage: 10).open()
        #expect(table.makeExport()?.costNote == "Cloudflare D1 charges for reading them.")
        #expect(try await Fixture(FakeServer([.users(30)]), Services.bigQuery, rowsPerPage: 10).open().makeExport()?.costNote == nil)
        #expect(try await Fixture().open().makeExport()?.costNote == nil)
    }

    // MARK: Editing

    @Test func theGridSaysWhyItIsReadOnly() async throws {
        #expect(try await Fixture(FakeServer(), Services.bigQuery).open().editBlocker == .service(.bigquery))
        #expect(try await Fixture(FakeServer(), .file(SQLiteFile(path: "/a.db", isReadOnly: true))).open().editBlocker == .readOnlyFile(isImmutable: false))
        #expect(try await Fixture(FakeServer(), .file(SQLiteFile(path: "/a.db", isImmutable: true))).open().editBlocker == .readOnlyFile(isImmutable: true))
        for service in [Services.file, Services.d1, .libSQL] { #expect(try await Fixture(FakeServer(), service).open().isEditable) }
        for blocker in [EditBlocker.service(.bigquery), .readOnlyFile(isImmutable: false), .readOnlyFile(isImmutable: true)] { #expect(blocker.title.hasPrefix("Read-only") && blocker.explanation.hasSuffix(".")) }
    }

    /// D1 rounds them, and another row can have that number (D1-3).
    @Test func aRoundedKeyIdentifiesNothing() async throws {
        let server = FakeServer()
        var rows = server.rows(of: "users")
        rows[0][0] = .decimal("≈9007199254740992")
        server.setRows(rows, of: "users")
        let fixture = try Fixture(server, Services.d1), table = try await fixture.open()
        #expect(throws: DBError.self) { try table.commit(.text("x"), to: GridCell(row: 0, column: 1)) }
        table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 0)))
        #expect(table.inspectedRow?.fields.contains(where: \.isEditable) == false)
        table.deleteRows([0])
        #expect(table.staged.isEmpty)
        table.filterByFocusedValue()
        #expect(table.alert?.message == "This value cannot be a filter" && table.request.filter == .none)
        table.alert = nil
        table.duplicateRows()
        #expect(table.alert?.message == "A copy would not be the same" && table.staged.isEmpty)
        // The others are as always.
        try fixture.edit { try table.commit(.text("new@example.com"), to: GridCell(row: 1, column: 1)) }
        #expect(!table.staged.isEmpty)
    }

    /// `≈9007199254740992` would go into a column of numbers as a text, and nobody would notice.
    @Test func roundedNumbersNeverBecomeAnInsert() async throws {
        let server = FakeServer(), fixture = try Fixture(server, Services.d1), query = try await fixture.query("SELECT id FROM users")
        server.answer("SELECT id FROM users", ResultSet(columns: [ResultColumn(name: "id", kind: .decimal)], rows: [[.int(1)], [.decimal("≈9007199254740992")]]))
        try await fixture.run(query)
        let rows = try #require(query.selectedResult?.set), context = fixture.workspace.context, table = ObjectRef(name: "users")
        #expect(throws: Failure.self) { try context.copy(rows, as: .insert, layout: GridLayout(), table: table) }
        #expect(fixture.clipboard.text == nil)
        try context.copy(rows, as: .csv, layout: GridLayout(), table: table)
        #expect(fixture.clipboard.text?.contains("≈9007199254740992") == true)

        fixture.saveLocation.url = fixture.folder.url.appending(path: "users.sql")
        fixture.workspace.perform(.export)
        let export = try #require(query.export)
        export.format = .sql
        export.start()
        try await until { export.phase != .choosing && !export.isRunning }
        guard case .failed(let failure) = export.phase else { throw Failure("It exported \(export.phase).") }
        #expect(failure.message == "An INSERT would store other numbers" && failure.detail?.contains("CAST(id AS TEXT)") == true)
        #expect(try fixture.dumpFiles.isEmpty)
    }

    // MARK: Names

    @Test func aServiceHasNoDatabasesToChoose() async throws {
        for service in [Services.file, Services.d1, .libSQL, Services.bigQuery] {
            let fixture = try Fixture(FakeServer(), service)
            try await fixture.start()
            #expect(!fixture.workspace.canChooseDatabase && !fixture.workspace.hasNoDatabase && !fixture.workspace.canPerform(.switchDatabase))
        }
    }

    @Test func theDatasetOfTheConnectionIsTheFirstOne() async throws {
        let server = FakeServer()
        server.state.withLock { $0.schemas = ["archive", "public", "shop"] }
        let fixture = try Fixture(server, .bigQuery(BigQueryProject(project: "acme", dataset: "shop")))
        fixture.workspace.start()
        try await until { fixture.workspace.catalog.schema != nil }
        #expect(fixture.workspace.catalog.schema == "shop" && fixture.workspace.connection.schemaNoun.singular == "Dataset")
    }

    /// The dataset has a menu of its own, where the user can choose another one.
    @Test func theWindowSaysWhereItIs() throws {
        func subtitle(_ service: ConnectionService) throws -> String { try Fixture(FakeServer(), service).workspace.connection.windowSubtitle }
        #expect(try subtitle(Services.file) == "notes.db" && subtitle(Services.d1) == "Cloudflare D1")
        #expect(try subtitle(.libSQL) == "shop-acme.turso.io" && subtitle(Services.bigQuery) == "acme-analytics")
        #expect(try Fixture().workspace.connection.windowSubtitle == "db.example.com")
    }

    @Test func aSheetNamesThePlaceOnce() throws {
        func path(_ service: ConnectionService, _ database: String? = "main") throws -> String { try Fixture(FakeServer(), service).workspace.connection.path(to: database) }
        #expect(try path(Services.file) == "Shop › notes.db")
        #expect(try path(Services.d1) == "Shop" && path(.libSQL) == "Shop")
        #expect(try path(Services.bigQuery, nil) == "Shop › acme-analytics.public")
        #expect(try Fixture().workspace.connection.path(to: "shop") == "Shop › shop")
        #expect(try Fixture(engine: .redis, database: "0").workspace.connection.path(to: "0") == "Shop › Database 0")
    }

    @Test func aBusyFileIsExplainedAndCanBeTriedAgain() async throws {
        let server = FakeServer(), busy = DBError.server(ServerError(message: "The file is in use by another app, which did not let go of it in time. Try again.", code: "SQLITE_BUSY"))
        let failure = Failure(busy)
        #expect(failure.isBusy && !failure.message.contains("SQLITE"))
        #expect(try Fixture(server, Services.file).workspace.connection.busyTitle == "The file is busy" && Fixture(server, .libSQL).workspace.connection.busyTitle == "The database is busy")
        #expect(!Failure(DBError.server(ServerError(message: "no such table: a", code: "SQLITE_ERROR"))).isBusy)
        let fixture = try Fixture(server, Services.file), query = try await fixture.query("SELECT * FROM users")
        server.fail(.execute, busy)
        try await fixture.run(query)
        #expect(query.results.first?.outcome == .failed(failure))
        query.tryAgain()
        try await query.settled()
        #expect(query.results.map(\.outcome) == [.finished] && server.calls(.execute) == 2)
    }

    /// D14: what the session said is worth more than what the app knows about the engine.
    @Test func theReadOnlyModeSaysWhoGuaranteesIt() async throws {
        let server = FakeServer(), guarantee = ReadOnlyGuarantee.server(reason: "SQLite has the file open only to read.")
        server.state.withLock { $0.guarantee = guarantee }
        let fixture = try Fixture(server, Services.file, safeMode: .readOnly)
        #expect(fixture.workspace.link.guarantee == nil)
        try await fixture.start()
        #expect(fixture.workspace.link.guarantee == guarantee)
        #expect(SafeMode.readOnlyExplanation(for: .sqlite, guarantee: guarantee) == "The safe mode of this connection is Read-only. SQLite has the file open only to read.")
        #expect(SafeMode.readOnlyExplanation(for: .sqlite, guarantee: .unchecked) == SafeMode.readOnlyExplanation(for: .sqlite))
        fixture.workspace.link.disconnect()
        #expect(fixture.workspace.link.guarantee == nil)
        // A session that can write guarantees nothing.
        let writable = try Fixture(server, Services.file)
        try await writable.start()
        #expect(writable.workspace.link.guarantee == nil)
    }

    // MARK: Completion

    @Test func theFirstWordsAreTheOnesOfTheDialect() async throws {
        for (service, word, other) in [(Services.file, "PRAGMA", "MERGE"), (Services.bigQuery, "MERGE", "PRAGMA")] {
            let fixture = try Fixture(FakeServer(), service)
            try await fixture.start()
            func words(_ text: String) async -> [String] {
                await QueryCompletions(catalog: fixture.workspace.catalog, language: .sql(service.engine == .sqlite ? .sqlite : .bigquery), usesCatalog: true).list(in: text, at: text.utf16.count)?.items.map(\.label) ?? []
            }
            #expect(await words(String(word.prefix(3))).first == word)
            #expect(await !words(String(other.prefix(3))).contains { $0 == other && service.engine == .bigquery })
        }
    }
}
