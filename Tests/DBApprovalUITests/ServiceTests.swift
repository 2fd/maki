import DBAgent
import DBCore
import DBDesign
import DBPolicy
import DBStore
import Foundation
import SwiftUI
import Testing
@testable import DBApprovalUI

enum Services {
    static func warehouse(_ name: String = "Warehouse", access: AgentAccess = .readOnly, environment: ConnectionEnvironment = .production) -> ConnectionConfig {
        ConnectionConfig(name: name, engine: .bigquery, environment: environment, alias: "warehouse", agentAccess: access,
                         service: .bigQuery(BigQueryProject(project: "acme-analytics", dataset: "shop", location: "EU", billingProject: "acme-billing")))
    }
    static let file = ConnectionConfig(name: "Notes", engine: .sqlite, alias: "notes", service: .file(SQLiteFile(path: "/Users/ada/Library/Application Support/Notes/notes.db")))
    static let d1 = ConnectionConfig(name: "Edge", engine: .sqlite, environment: .staging, alias: "edge",
                                     service: .d1(D1Database(accountID: "0123456789abcdef0123456789abcdef", databaseID: "5f1c9a52-7d0e-4c39-9c3a-6b1f1f5f0a11")))
    static let turso = ConnectionConfig(name: "Turso", engine: .sqlite, hosts: [HostPort(host: "shop-acme.turso.io", port: 443)], alias: "turso", service: .libSQL)

    static let priced = QueryEstimate(scan: .atMost(12 << 30), cost: .init(amount: 0.0732), billingProject: "acme-billing", region: "US", kind: .read, statementType: "SELECT")
    static let unpriced = QueryEstimate(scan: .atMost(12 << 30), billingProject: "acme-billing", region: "EU", kind: .read, statementType: "SELECT", warnings: [
        StatementWarning(severity: .info, message: "This app does not know the price of EU. In the United States it would be about $0.07."),
    ])
    static let unknown = QueryEstimate(billingProject: "acme-billing", region: "EU", kind: .read, warnings: [
        StatementWarning(severity: .caution, message: "It reads data that is not in BigQuery, so nobody knows how much it costs."),
    ])
}

/// As the broker makes it.
func makeRequest(_ statement: String = "SELECT country, sum(total)\nFROM shop.orders\nGROUP BY country", on connection: ConnectionConfig, _ estimate: QueryEstimate?, _ guarantee: ReadOnlyGuarantee? = nil,
                 reason: String? = nil) -> ApprovalRequest {
    let base = makeRequest(.query(statement: statement), on: connection, reason: reason)
    var assessment = base.assessment
    assessment.warnings += estimate?.warnings ?? []
    return ApprovalRequest(receivedAt: base.receivedAt, expiresAt: base.expiresAt, peer: base.peer, connection: connection, database: connection.database, operation: base.operation, access: connection.agentAccess,
                           assessment: assessment, reason: reason, rowLimit: 1_000, estimate: estimate, guarantee: guarantee)
}

/// What the panel, the settings and the log say about the services (BQ-2, D14, D1-2).
struct ServiceContentTests {
    @Test func thePanelSaysWhatItReadsAndCosts() throws {
        let cost = try #require(ApprovalContent(makeRequest(on: Services.warehouse(), Services.priced)).cost)
        #expect((cost.amount, cost.price, cost.isPriceUnknown) == ("Up to 12 GiB", "About $0.07", false))
        #expect((cost.payer, cost.region) == ("acme-billing", "US"))
        #expect(cost.spoken == "Reads up to 12 GiB. Costs about $0.07. Billed to acme-billing. Region US.")
        #expect(cost.facts.map(\.value) == ["Up to 12 GiB, about $0.07", "acme-billing, US"])
    }

    @Test(arguments: [(QueryEstimate.Scan.atLeast(3 << 20), "3 MiB or more"), (.unknown, "Unknown amount"), (.atMost(0), "Up to 0 bytes"), (.atMost(-5), "Up to 0 bytes"), (.atMost(1_500), "Up to 1.5 KiB"),
                      (.atMost(.max), "Up to 8192 PiB")])
    func anyAmountHasWords(_ scan: QueryEstimate.Scan, _ text: String) { #expect(CostContent(QueryEstimate(scan: scan)).amount == text) }

    /// Never as if it were free.
    @Test func whatNobodyKnowsIsUnknown() throws {
        let content = ApprovalContent(makeRequest(on: Services.warehouse(), Services.unpriced)), cost = try #require(content.cost)
        #expect(cost.price == "Cost unknown" && cost.isPriceUnknown && cost.spoken.contains("Cost unknown."))
        #expect(content.warnings.contains { $0.message.contains("does not know the price of EU") })
        // The session could not tell, so what the connection says is all that there is.
        let silent = try #require(ApprovalContent(makeRequest(on: Services.warehouse(), nil)).cost)
        #expect((silent.amount, silent.price, silent.payer, silent.region) == ("Unknown amount", "Cost unknown", "acme-billing", "EU"))
        #expect(CostContent(QueryEstimate(scan: .atMost(1), cost: .init(amount: 0.0001))).price == "Less than $0.01")
        #expect(CostContent(QueryEstimate(scan: .atMost(1), cost: .init(amount: 1234.5, currency: "EUR"))).price == "About 1,234.50 EUR")
    }

    @Test func otherStatementsHaveNoCost() {
        #expect(ApprovalContent(makeRequest()).cost == nil)
        #expect(ApprovalContent(makeRequest(on: Services.d1, nil)).cost == nil)
        #expect(ApprovalContent(makeRequest(.schema(object: nil), on: Services.warehouse())).cost == nil)
    }

    /// The names come from the connection and from the service.
    @Test func hiddenCharactersInTheProjectAreSpelledOut() {
        #expect(CostContent(QueryEstimate(billingProject: "acme\u{202E}x")).payer == "acme⟨U+202E⟩x")
    }

    @Test(arguments: [
        (Services.warehouse(), "BigQuery · acme-analytics.shop"), (Services.file, "SQLite · notes.db"), (Services.d1, "Cloudflare D1 · 5f1c9a52-7d0e-4c39-9c3a-6b1f1f5f0a11"),
        (Services.turso, "Turso · shop-acme.turso.io"), (makeConnection(), "PostgreSQL · shop"), (makeConnection(engine: .memcached, database: nil), "Memcached"),
    ])
    func thePlaceIsHowTheUserKnowsIt(_ connection: ConnectionConfig, _ place: String) {
        let content = ApprovalContent(makeRequest(connection.engine == .memcached ? .query(statement: "get a") : .query(statement: "SELECT 1"), on: connection))
        #expect(content.place == place && !content.isOtherDatabase)
        #expect(content.placeDetail?.contains("Charged by rows read") == [.d1, .turso].contains(connection.serviceKind))
    }

    @Test func whoStopsChangesIsWhatTheSessionSaid() {
        let server = ApprovalContent(makeRequest(on: Services.warehouse(), nil, .server(reason: "The token only reads.")))
        #expect(server.guarantee == .server(reason: "The token only reads.") && server.guaranteeTitle == "Read-only is enforced by BigQuery")
        // Also when the sentence says that the server did refuse something.
        let app = ApprovalContent(makeRequest(on: Services.d1, nil, .app(reason: "Cloudflare refused a change, and nobody could check the rest.")))
        #expect(app.guaranteeTitle == "Read-only is enforced only by this app")
        #expect(ApprovalContent(makeRequest(on: Services.warehouse(), nil, .nothingRuns(reason: "It proves nothing."))).guaranteeTitle == "This session would run nothing")
        let writable = ApprovalContent(makeRequest(on: Services.warehouse(access: .readWrite), nil))
        #expect(writable.guarantee == nil && writable.guaranteeTitle == nil)
    }

    /// A dump reads every row, and nobody estimates it (D1-4).
    @Test(arguments: [(Services.d1, true), (Services.turso, true), (Services.file, false), (makeConnection(), false)]) func aDumpSaysThatItIsCharged(_ connection: ConnectionConfig, _ isCharged: Bool) {
        let dump = AgentOperation.dump(DumpRequest(format: .sql), path: "/Users/ada/edge.sql")
        #expect(ApprovalContent(makeRequest(dump, on: connection)).placeDetail?.contains("Charged by rows read") == (isCharged ? true : nil))
    }

    /// The service writes them, and it can quote names.
    @Test func warningsOfTheServiceShowEveryCharacter() {
        let estimate = QueryEstimate(kind: .read, warnings: [StatementWarning(severity: .caution, message: "It reads “orders\u{202E}”.")])
        #expect(ApprovalContent(makeRequest(on: Services.warehouse(environment: .local), estimate)).warnings.map(\.message) == ["It reads “orders⟨U+202E⟩”."])
    }

    // MARK: Log

    private func item(_ record: AuditRecord, on connection: ConnectionConfig) throws -> ActivityItem { ActivityItem(StoreAuditSink.entry(for: record, on: connection)) }

    @Test func theLogKeepsWhatItReads() throws {
        var record = makeRecord(on: Services.warehouse())
        record.usage = .init(estimate: Services.unknown, rowsRead: nil)
        let refused = try item(record, on: Services.warehouse())
        #expect(refused.usageFacts.map(\.label) == ["Estimate", "Region"] && refused.usageFacts.map(\.value) == ["Unknown amount, cost unknown", "EU"])
        // D7: whose project pays is of the connection.
        #expect(refused.entry.details.map { String(decoding: $0, as: UTF8.self).contains("acme") } == false)
        // The store does not look into the details, and a warning can quote the statement.
        #expect(refused.entry.details.map { String(decoding: $0, as: UTF8.self).contains("not in BigQuery") } == false)

        var read = makeRecord(on: Services.d1)
        read.usage = .init(rowsRead: 5_400)
        let edge = try item(read, on: Services.d1)
        #expect(edge.usageFacts.map(\.label) == ["Rows read"] && edge.usageFacts.map(\.value) == [5_400.formatted()] && edge.serviceName == "Cloudflare D1")
        #expect(try item(makeRecord(), on: makeConnection()).usageFacts.isEmpty)
    }

    /// Next to what was estimated. BigQuery charges for more than it reads in a small table, and for nothing if it had the answer.
    @Test(arguments: [(5 << 20, 10 << 20, ["5 MiB", "10 MiB"]), (3 << 30, 3 << 30, ["3 GiB"]), (0, 0, ["0 bytes"])] as [(Int64, Int64, [String])])
    func theLogSaysWhatWasRead(_ read: Int64, _ billed: Int64, _ values: [String]) throws {
        var record = makeRecord(on: Services.warehouse())
        record.usage = .init(bytesRead: read, bytesBilled: billed)
        let facts = try item(record, on: Services.warehouse()).usageFacts
        #expect(facts.map(\.label) == Array(["Data read", "Charged as"].prefix(values.count)) && facts.map(\.value) == values)
        // An answer without the charge is not one with the same charge.
        record.usage = .init(bytesRead: read)
        #expect(try item(record, on: Services.warehouse()).usageFacts.last?.value == "Unknown")
    }

    /// DMP-9: the engine of the three is SQLite.
    @Test(arguments: [
        (ConnectionService.file(SQLiteFile(path: "/a.db")), nil, "SQLite undid it.", "SQLite undoes it, so"),
        (.d1(D1Database(accountID: "a", databaseID: "b")), nil, "If Cloudflare D1 already had the file, it went on", "If Cloudflare D1 already has the file, it goes on"),
        (.libSQL, "Turso can save a restore in parts", "Turso can save a restore in parts", "Turso may have saved a part"),
    ] as [(ConnectionService, String?, String, String)])
    func whatARestoreLeavesDependsOnTheService(_ service: ConnectionService, _ failed: String?, _ stopped: String, _ warning: String) throws {
        let connection = ConnectionConfig(name: "Edge", engine: .sqlite, hosts: service.hasHost ? [HostPort(host: "db.acme.io", port: 443)] : [], agentAccess: .readWrite, service: service)
        func restore(_ outcome: AuditOutcome, stop: AuditRecord.Stop? = nil) throws -> ActivityItem {
            try item(makeRecord(makeRestore(), on: connection, outcome: outcome, stop: stop), on: connection)
        }
        let failure = try restore(.failed(message: "no such table")).explanation
        #expect(failed.map { failure.contains($0) } ?? (failure == "You approved it, but it failed."))
        #expect(try restore(.outcomeUnknown(message: "It was stopped."), stop: .init()).explanation.contains(stopped))
        #expect(try restore(.running).stopWarning?.hasPrefix(warning) == true)
    }

    @Test func anApprovalWhoseTermsChangedSaysSo() throws {
        let item = try item(makeRecord(on: Services.warehouse(), outcome: .denied(.termsChanged), wasAnswered: true), on: Services.warehouse())
        #expect(item.outcome.title == "Not run")
        #expect(item.explanation == "You approved it, but what you were told about it changed before it ran.")
    }
}

/// The access that the app itself pauses (D1-2), and what else needs Touch ID (BQ-3, D13).
@MainActor
struct AlarmTests {
    private let backend = SwitchableBackend(), device = FakeDevice()
    private let alarm = AgentAlarm(.readChangedDatabase, date: Date(timeIntervalSince1970: 1_790_000_000), connectionName: "Edge", requestID: UUID())

    private func store() -> AgentPolicyStore { AgentPolicyStore(vault: ConnectionVault(backend: backend), authenticator: device.authenticator()) }

    @Test func anAlarmPausesTheAccessUntilTheUserTurnsItOn() async throws {
        let store = store(), pending = FakePending()
        store.connect(to: pending)
        await store.pause(because: alarm)
        #expect(store.policy.isPaused && store.alarm == alarm)
        #expect(await pending.denials == [.agentAccessPaused])
        #expect(alarm.explanation.hasPrefix("A statement that should only read changed “Edge”, and the change is saved."))

        // Also after the app starts again.
        let next = self.store()
        #expect(await next.currentPolicy().isPaused && next.alarm == alarm)
        let change = Task { try await next.update { $0.isPaused = false } }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        #expect(next.alarm == alarm)
        try device.answer(.succeeded)
        try await change.value
        #expect(!next.policy.isPaused && next.alarm == nil)
        let last = self.store()
        #expect(await !last.currentPolicy().isPaused && last.alarm == nil)
    }

    @Test func itPausesAlsoWhenNothingCanBeSaved() async {
        let broken = AgentPolicyStore(vault: ConnectionVault(backend: BrokenBackend(error: .accessDenied)), authenticator: device.authenticator())
        await broken.pause(because: alarm)
        #expect(broken.policy.isPaused && broken.alarm == alarm)
        backend.saveError.withLock { $0 = .accessDenied }
        let store = store()
        await store.pause(because: alarm)
        #expect(await store.currentPolicy().isPaused && store.alarm == alarm)
    }

    /// The question was about the rules before the alarm.
    @Test func aChangeThatWaitsForTouchIDDoesNotUndoTheAlarm() async throws {
        let store = store()
        await store.load()
        let change = Task { try await store.update { $0.maximumRows = 100_000 } }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        await store.pause(because: alarm)
        try device.answer(.succeeded)
        await #expect(throws: AgentPolicyError.changedMeanwhile) { try await change.value }
        #expect(store.policy.isPaused && store.alarm == alarm)
    }

    /// Something that was approved before the pause can still end with an alarm.
    @Test func anAlarmDuringAPauseIsNotLost() async throws {
        let store = store()
        try await store.update { $0.isPaused = true }
        let change = Task { try await store.update { $0.isPaused = false } }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        await store.pause(because: alarm)
        try device.answer(.succeeded)
        await #expect(throws: AgentPolicyError.changedMeanwhile) { try await change.value }
        #expect(store.policy.isPaused && store.alarm == alarm)
    }

    @Test func whatMacOSAsksSaysEverythingThatChanges() async throws {
        let store = store(), repository = ConnectionRepository(vault: ConnectionVault(backend: backend), authorizer: store.accessAuthorizer)
        var saved = Services.warehouse()
        saved.agentCredentials = AgentCredentials(password: "secret")
        saved = try await repository.add(saved)
        @MainActor func ask(_ change: (inout ConnectionConfig) -> Void) async throws -> String? {
            var changed = saved
            change(&changed)
            let update = Task { [changed] in try await repository.update(changed) }
            try await eventually("macOS asks") { !device.asking.isEmpty }
            let reason = device.asking.first.flatMap(\.reason)
            try device.answer(.cancelled)
            await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await update.value }
            return reason
        }
        #expect(try await ask { $0.limits = QueryLimits(bytesPerQuery: 5 << 30) } == "let each query read up to 5 GiB in “Warehouse”")
        #expect(try await ask { $0.agentCredentials = nil } == "let agents log in as you do in “Warehouse”")
        #expect(try await ask { $0.agentCredentials?.password = "other" } == "change the login of agents in “Warehouse”")
        #expect(try await ask { $0.suggestedDuration = .hours2 } == "suggest approving “For 2 Hours” in “Warehouse”")
        #expect(try await ask { ($0.agentAccess, $0.agentCredentials, $0.limits) = (.readWrite, nil, QueryLimits(bytesPerQuery: 5 << 30)) }
            == "change the CLI mode (read: ask, update: ask, delete: ask), let each query read up to 5 GiB, and let agents log in as you do in “Warehouse”")
    }
}

extension WindowTests {
    @MainActor @Suite
    struct ServiceSnapshotTests {
        private func panel(_ name: String, _ request: ApprovalRequest, height: CGFloat = 875) async throws {
            let model = ApprovalModel(request, authenticator: FakeDevice().authenticator(), allowsPassword: true, time: .system, completion: { _ in })
            model.flow.frontChanged(true)
            model.visibilityChanged(true)
            try await eventually("the sensor is on") { model.flow.phase == .sensing }
            let view = ApprovalView(model, availableHeight: height), size = fittingSize(of: view)
            #expect(size.width == ApprovalView.width && size.height > 250 && size.height <= height, "\(name) is \(size.height) points high")
            try await snapshot("approval-\(name)", size: size) { view }
        }

        @Test func bigQuery() async throws {
            let guarantee = ReadOnlyGuarantee.server(reason: "BigQuery refuses every change with the token of this session. The app checked it when it connected.")
            try await panel("bigquery-price", makeRequest(on: Services.warehouse(), Services.priced, guarantee, reason: "Revenue by country for the board."))
            try await panel("bigquery-no-price", makeRequest(on: Services.warehouse(environment: .local), Services.unpriced, guarantee))
            try await panel("bigquery-unknown", makeRequest(on: Services.warehouse(environment: .staging), Services.unknown, .unchecked))
            // A name of the usual length, and the longest region.
            let faraway = QueryEstimate(scan: .atMost(1_023 << 20), billingProject: "acme-analytics-production-eu", region: "northamerica-northeast1", kind: .read, statementType: "SELECT", warnings: Services.unknown.warnings)
            try await panel("bigquery-faraway", makeRequest(on: Services.warehouse(), faraway, guarantee))
            let columns = (1...30).map { "  sum(IF(week = \($0), total, 0)) AS week_\($0)," }
            try await panel("bigquery-small-screen", makeRequest((["SELECT"] + columns + ["  country", "FROM shop.orders", "GROUP BY country"]).joined(separator: "\n"), on: Services.warehouse(), faraway, guarantee,
                                                                 reason: String(repeating: "The reason goes on. ", count: 20)), height: 690)
            var long = Services.warehouse(String(repeating: "Analytics of the subsidiary ", count: 4), access: .readWrite)
            long.service = .bigQuery(BigQueryProject(project: String(repeating: "acme-", count: 12), dataset: String(repeating: "dataset_", count: 10)))
            let estimate = QueryEstimate(scan: .atLeast(999 << 40), billingProject: String(repeating: "acme-billing-", count: 8), region: "northamerica-northeast1", kind: .unknown, statementType: "MERGE", warnings: Services.unknown.warnings)
            try await panel("bigquery-long", makeRequest(on: long, estimate, reason: String(repeating: "The reason goes on. ", count: 20)), height: 690)
        }

        @Test func databasesOfSQLite() async throws {
            try await panel("sqlite", makeRequest("SELECT title FROM notes ORDER BY updated_at DESC", on: Services.file, nil,
                                                  .server(reason: "SQLite has the file open only to read, and refuses every statement that does more than that.")))
            try await panel("d1", makeRequest("SELECT count(*) FROM sessions", on: Services.d1, nil,
                                              .app(reason: "This app blocks changes, but the token could make them. With a token that only has D1 Read, Cloudflare refuses them too.")))
            try await panel("d1-dump", makeRequest(.dump(DumpRequest(format: .sql), path: "/Users/ada/Backups/edge.sql.partial"), on: Services.d1, reason: "A copy before the migration."))
        }

        @Test func alarm() async throws {
            let folder = try TemporaryFolder(), store = AgentPolicyStore(vault: ConnectionVault(backend: InMemoryVaultBackend()), authenticator: FakeDevice().authenticator())
            let tool = folder.url.appending(path: "Maki.app/Contents/Helpers/\(AppIdentity.cliName)")
            try makeFile(at: tool, "#!/bin/sh", isExecutable: true)
            let model = AgentSettingsModel(store: store, tool: CommandLineTool(executable: tool), home: folder.url, otherFolders: [], defaults: try #require(UserDefaults(suiteName: "approval-ui-\(UUID().uuidString)")),
                                           socketPath: "/Users/ada/Library/Application Support/dev.frami.maki/agent.sock")
            await model.load()
            await store.pause(because: AgentAlarm(.readChangedDatabase, date: Date(timeIntervalSince1970: 1_790_000_000), connectionName: "Edge", requestID: UUID()))
            try await snapshot("settings-alarm", size: CGSize(width: 520, height: 920)) { AgentSettingsView(model) {} }
        }

        @Test func activity() async throws {
            let folder = try TemporaryFolder(), history = HistoryStore(url: folder.url.appending(path: "history.sqlite")), warehouse = Services.warehouse(), connections = [warehouse, Services.d1]
            let sink = StoreAuditSink(history: history, connections: StubDirectory(connections: connections))
            var edge = makeRecord(.query(statement: "SELECT count(*) FROM sessions"), on: Services.d1)
            edge.usage = .init(rowsRead: 184_220)
            await sink.record(edge)
            var query = makeRecord(.query(statement: "SELECT country, sum(total) FROM shop.orders GROUP BY country"), on: warehouse, outcome: .denied(.termsChanged), wasAnswered: true)
            query.usage = .init(estimate: Services.priced)
            await sink.record(query)
            let model = AgentActivityModel(history: history, sink: sink)
            await model.load()
            model.selection = model.items.first?.id
            try await snapshot("activity-services", size: CGSize(width: 980, height: 560)) { AgentActivityView(model) }
        }
    }
}
