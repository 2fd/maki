import AppKit
import DBCore
import DBStore
import Foundation
import Synchronization
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// As the app connects them.
private struct VaultDirectory: ConnectionDirectory {
    let vault: ConnectionVault
    func allConnections() async throws -> [ConnectionConfig] { try await vault.connections() }
}

/// The log of agent requests (SEC-3) and what never gets into it (CON-9).
@MainActor
struct ActivityTests {
    private let folder: TemporaryFolder
    private let history: HistoryStore
    private let sink: StoreAuditSink
    private let shop = makeConnection("Shop production")

    init() throws {
        folder = try TemporaryFolder()
        history = HistoryStore(url: folder.url.appending(path: "history.sqlite"))
        sink = StoreAuditSink(history: history, connections: StubDirectory(connections: [shop]))
    }

    private func recorded(_ record: AuditRecord) async throws -> ActivityItem {
        await sink.record(record)
        return ActivityItem(try #require(try await history.page().entries.first))
    }

    @Test func keepsEverythingAboutARequest() async throws {
        let record = makeRecord(.query(statement: "SELECT * FROM orders"), on: shop, outcome: .succeeded(rows: 12), reason: "Because", duration: 1.5)
        let item = try await recorded(record)
        #expect(item.id == record.id)
        #expect(item.entry.origin == .agent && item.entry.status == .succeeded)
        #expect(item.entry.engine == .postgres && item.entry.connectionID == shop.id && item.entry.connectionName == "Shop production")
        #expect(item.entry.statement == "SELECT * FROM orders" && item.entry.rowCount == 12 && item.entry.duration == 1.5)
        #expect(item.requester == Requester(record.peer))
        #expect(item.reason == "Because")
        #expect(item.outcome.title == "Ran" && item.result == "12 rows")
    }

    @Test(arguments: [
        (AuditOutcome.succeeded(rows: 0), HistoryStatus.succeeded, "Ran"), (.failed(message: "no"), .failed, "Failed"),
        (.blocked(reasons: ["a", "b"]), .blocked, "Blocked"), (.denied(.deniedByUser), .denied, "Denied"), (.denied(.expired), .denied, "Expired"),
        (.denied(.requesterDisconnected), .cancelled, "Withdrawn"), (.denied(.appLocked), .denied, "Denied"), (.denied(.approvalMismatch), .denied, "Denied"),
        (.running, .running, "Running"), (.outcomeUnknown(message: "The connection was lost."), .outcomeUnknown, "Unknown"),
    ])
    func everyOutcomeHasAStatus(_ outcome: AuditOutcome, _ status: HistoryStatus, _ title: String) async throws {
        let item = try await recorded(makeRecord(on: shop, outcome: outcome))
        #expect(item.entry.status == status)
        #expect(item.outcome.title == title)
        #expect(!item.explanation.isEmpty)
        if case .blocked = outcome { #expect(item.entry.errorMessage == "a\nb") }
    }

    /// A request that the user approved can still end in a way that usually means that nobody answered.
    @Test(arguments: [
        (AuditOutcome.denied(.requesterDisconnected), true, "Withdrawn", "You approved it, but the requester left before it ran."),
        (.denied(.requesterDisconnected), false, "Withdrawn", "The requester left before you answered."),
        (.denied(.connectionChanged), true, "Not run", "You approved it, but the connection changed before it ran."),
        (.denied(.connectionChanged), false, "Denied", "The connection changed while it waited. It didn’t run."),
        (.denied(.appLocked), true, "Not run", "You approved it, but \(AppIdentity.appName) was locked before it ran."),
        (.denied(.agentAccessPaused), true, "Not run", "You approved it, but the CLI mode was paused before it ran."),
        (.denied(.deniedByUser), true, "Denied", "You denied it. It didn’t run."),
        (.denied(.approvalMismatch), true, "Denied", "The approval was for another request. It didn’t run."),
        (.failed(message: "no"), true, "Failed", "You approved it, but it failed."),
        (.failed(message: "no"), false, "Failed", "It failed before you were asked. It didn’t run."),
    ])
    func theLogKeepsWhatTheUserDecided(_ outcome: AuditOutcome, _ wasAnswered: Bool, _ title: String, _ explanation: String) async throws {
        let item = try await recorded(makeRecord(on: shop, outcome: outcome, wasAnswered: wasAnswered))
        #expect(item.entry.wasAnswered == wasAnswered)
        #expect(item.outcome.title == title)
        #expect(item.explanation == explanation)
    }

    /// The CLI mode allowed it: nobody approved anything, and the log must not say so.
    @Test(arguments: [
        (AuditOutcome.succeeded(rows: 1), "Ran", "It was allowed without asking you and it ran."), (.failed(message: "no"), "Failed", "It was allowed without asking you, but it failed."),
        (.running, "Running", "It was allowed without asking you, and it hasn’t finished."),
        (.denied(.connectionChanged), "Not run", "It was allowed without asking you, but the connection changed before it ran."),
    ])
    func theLogSaysWhatRanWithoutAsking(_ outcome: AuditOutcome, _ title: String, _ explanation: String) async throws {
        var record = makeRecord(on: shop, outcome: outcome, wasAnswered: false)
        record.wasAllowed = true
        let item = try await recorded(record)
        #expect(item.outcome.title == title && item.explanation == explanation && !item.entry.wasAnswered)
    }

    /// An approval for a while, and what ran because of it (APR-9).
    @Test func theLogSaysWhatAnApprovalCovered() async throws {
        for (duration, level, text) in [(ApprovalDuration.once, AgentAction.read, "You approved it and it ran."), (.minutes15, .read, "You approved it (and other reads for 15 minutes) and it ran."),
                                        (.untilQuit, .delete, "You approved it (and other reads, updates and deletes until the requester quits) and it ran.")] {
            var record = makeRecord(on: shop, outcome: .succeeded(rows: 1))
            (record.approvedFor, record.approvedUpTo) = (duration, level)
            #expect(try await recorded(record).explanation == text)
        }
        var later = makeRecord(on: shop, outcome: .succeeded(rows: 1), wasAnswered: false)
        (later.wasAllowed, later.wasApprovedBefore) = (true, true)
        #expect(try await recorded(later).explanation == "An earlier approval allowed it and it ran.")
    }

    @Test func outcomesCanBeToldApartAtAGlance() async throws {
        var symbols: [String] = []
        for outcome in [AuditOutcome.succeeded(rows: 1), .failed(message: "no"), .blocked(reasons: ["no"]), .denied(.deniedByUser), .denied(.expired), .denied(.requesterDisconnected), .running, .outcomeUnknown(message: "no")] {
            symbols.append(try await recorded(makeRecord(on: shop, outcome: outcome)).outcome.symbol)
        }
        #expect(Set(symbols).count == symbols.count)
        for symbol in symbols { #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)") }
    }

    /// The real pipeline: the requester gets a general message, and the log does not say more about the connection than its name (D7).
    @Test func noServerNorUserReachesTheDisk() async throws {
        let harness = ApprovalHarness()
        let errors = [DBError.connection("Nothing accepts connections at db.example.com:5432."), .authentication("password authentication failed for user \"ada\"")]
        for error in errors {
            let broker = AgentBroker(connections: StubDirectory(connections: [shop]), policies: StubPolicies(), authority: harness.coordinator, lock: OpenLock(),
                                     sessions: NoServer(error: error), dumps: StubDumps(), copies: .unused, audit: sink)
            let reply = Task { try? await broker.handle(.run(AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"))), from: makePeer(folder: nil), progress: { _, _ in }) }
            try await eventually("it is shown") { harness.presenter.current != nil }
            await harness.clock.advance(.milliseconds(600))
            try harness.device.answer(.succeeded)
            #expect(await reply.value == nil)
        }
        let entries = try await history.page().entries
        #expect(entries.count == errors.count && entries.allSatisfy { $0.errorMessage?.isEmpty == false && $0.wasAnswered })
        for file in try FileManager.default.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for text in ["db.example.com", "\"ada\""] { #expect(bytes.range(of: Data(text.utf8)) == nil, "\(text) in \(file.lastPathComponent)") }
        }
    }

    /// Any process can send requests, and each read of a vault that the user refused may open a dialog of the Keychain (BLD-5).
    @Test func requestsDoNotReadAVaultThatCouldNotBeRead() async throws {
        let backend = SwitchableBackend(), device = FakeDevice()
        backend.loadError.withLock { $0 = .accessDenied }
        let vault = ConnectionVault(backend: backend), directory = VaultDirectory(vault: vault)
        let policies = AgentPolicyStore(vault: vault, authenticator: device.authenticator())
        let lock = AppLock(vault: vault, policies: policies, authenticator: device.authenticator(), curtain: FakeCurtain(), time: .system,
                           focus: FakeForeground().focus, workspace: NotificationCenter())
        let coordinator = ApprovalCoordinator(authenticator: device.authenticator(), policies: policies, time: .system, presenter: FakePresenter())
        let broker = AgentBroker(connections: directory, policies: policies, authority: coordinator, lock: lock, sessions: NoServer(), dumps: StubDumps(), copies: .unused,
                                 audit: StoreAuditSink(history: history, connections: directory))
        await lock.start()
        #expect(lock.problem != nil)
        await policies.load()
        let loads = backend.loadCount.withLock { $0 }
        for _ in 0..<5 {
            await #expect(throws: AgentError.self) {
                _ = try await broker.handle(.run(AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"))), from: makePeer(), progress: { _, _ in })
            }
        }
        #expect(backend.loadCount.withLock { $0 } == loads)
        #expect(try await history.page().entries.map(\.status) == Array(repeating: .denied, count: 5))
    }

    @Test func noSecretReachesTheDisk() async throws {
        let secret = "correct-horse"
        let statement = "ALTER USER ada PASSWORD '\(secret)'"
        await sink.record(makeRecord(.query(statement: statement), on: shop, outcome: .failed(message: "syntax error near \"\(secret)\""),
                                     reason: "The new URL is postgres://ada:\(secret)@db.example.com/shop"))
        await sink.record(makeRecord(.query(statement: statement), on: shop, outcome: .blocked(reasons: ["“\(secret)” is not allowed."])))
        // The connection is gone, so its engine is not known.
        await sink.record(makeRecord(.query(statement: statement), on: makeConnection("Gone"), outcome: .denied(.connectionChanged)))
        let entries = try await history.page().entries
        #expect(entries.count == 3)
        for entry in entries {
            #expect(!"\(entry)".contains(secret))
            #expect(!String(decoding: entry.details ?? Data(), as: UTF8.self).contains(secret))
            #expect(!entry.isStatementComplete)
        }
        for file in try FileManager.default.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil, "\(file.lastPathComponent)")
        }
    }

    @Test func theDetailsDoNotRepeatTheStatement() {
        let entry = StoreAuditSink.entry(for: makeRecord(.query(statement: "SELECT unusual_name"), on: shop), on: shop)
        #expect(!String(decoding: entry.details ?? Data(), as: UTF8.self).contains("unusual_name"))
    }

    @Test func schemaRequestsAreNotStatements() async throws {
        let list = try await recorded(makeRecord(.schema(object: nil), on: shop))
        #expect(list.isSchemaRequest && list.summary == "Schema")
        let object = try await recorded(makeRecord(.schema(object: "orders\u{202E}"), on: shop))
        #expect(object.isSchemaRequest && object.summary == "Schema of orders⟨U+202E⟩")
        #expect(object.entry.kind == .schemaRequest)
        #expect(try await recorded(makeRecord(on: shop)).entry.kind == .statement)
    }

    @Test func entriesWithoutReadableDetailsAreShown() {
        for details in [nil, Data("{}".utf8), Data([0xFF])] {
            let item = ActivityItem(HistoryEntry(connectionID: nil, connectionName: "Shop", engine: nil, origin: .agent, statement: "SELECT 1", status: .denied, details: details))
            #expect(item.requester == nil && item.reason == nil && item.outcome.title == "Denied")
        }
        let newer = Data(#"{"kind":"procedure","peer":{"chain":[{"pid":1,"name":"claude"}]},"denial":"somethingNew"}"#.utf8)
        let item = ActivityItem(HistoryEntry(connectionID: nil, connectionName: "Shop", engine: nil, origin: .agent, statement: "SELECT 1", status: .denied, details: newer))
        #expect(item.requester?.name == "claude")
    }

    // MARK: Model

    @Test func theListSearchesAndFollows() async throws {
        await sink.record(makeRecord(.query(statement: "SELECT * FROM orders"), on: shop))
        // What the user ran by hand is not here.
        try await history.record(HistoryEntry(connectionID: shop.id, connectionName: shop.name, engine: .postgres, origin: .user, statement: "SELECT 'mine'", status: .succeeded))
        let model = AgentActivityModel(history: history, sink: sink)
        let following = Task { await model.follow() }
        defer { following.cancel() }
        try await eventually("the first page") { model.state == .loaded }
        #expect(model.items.map(\.entry.statement) == ["SELECT * FROM orders"])
        model.selection = model.items.first?.id
        #expect(model.statement?.lineCount == 1)

        try await eventually("a new request shows up by itself") {
            await sink.record(makeRecord(.query(statement: "SELECT * FROM customers"), on: shop))
            return model.items.count > 1
        }
        #expect(model.selected?.entry.statement == "SELECT * FROM orders")

        model.searchText = "customers"
        try await eventually("the search") { !model.items.isEmpty && model.items.allSatisfy { $0.entry.statement.contains("customers") } }
        #expect(model.selection == nil && model.selected == nil && model.statement == nil)
        model.searchText = "nothing"
        try await eventually("no matches") { model.items.isEmpty }
        #expect(model.state == .loaded && model.isSearching)
    }

    /// The end takes the place of what was written before it ran, also in the details of the selected request.
    @Test func aRunningRequestTurnsIntoItsEnd() async throws {
        var record = makeRecord(.query(statement: "DELETE FROM carts"), on: shop, outcome: .running, duration: nil)
        let running = try await recorded(record)
        #expect(running.explanation == "You approved it, and it hasn’t finished." && running.entry.wasAnswered)
        let model = AgentActivityModel(history: history, sink: sink)
        await model.load()
        model.selection = record.id
        #expect(model.selected?.outcome.title == "Running")
        (record.outcome, record.duration) = (.succeeded(rows: 3), 1.5)
        #expect(try await recorded(record).outcome.title == "Ran")
        await model.load()
        #expect(model.items.count == 1 && model.selected?.outcome.title == "Ran" && model.statement != nil)
    }

    @Test func olderRequestsAreLoadedOnDemand() async throws {
        for number in 1...450 {
            try await history.record(HistoryEntry(connectionID: shop.id, connectionName: shop.name, engine: .postgres, origin: .agent, statement: "SELECT \(number)", status: .succeeded))
        }
        let model = AgentActivityModel(history: history)
        await model.load()
        #expect(model.items.count == 200 && model.hasMore)
        await model.loadMore()
        #expect(model.items.count == 400)
        // A refresh keeps what the user already loaded.
        await model.load()
        #expect(model.items.count == 400 && model.hasMore)
        await model.loadMore()
        #expect(model.items.count == 450 && !model.hasMore)
        #expect(Set(model.items.map(\.id)).count == 450)
        await model.loadMore()
        #expect(model.items.count == 450)
    }

    @Test func aBrokenFileIsAnErrorThatCanBeRetried() async throws {
        let model = AgentActivityModel(history: HistoryStore(url: folder.url))
        await model.load()
        guard case .failed(let message) = model.state else { return #expect(Bool(false), "It loaded a folder") }
        #expect(!message.isEmpty)
        // And the log does not stop the request that it is about.
        await StoreAuditSink(history: HistoryStore(url: folder.url), connections: StubDirectory(connections: [])).record(makeRecord())
    }
}
