import AppKit
import DBAgent
import DBCore
import DBDesign
import DBStore
import Foundation
import SwiftUI
import Testing
@testable import DBApprovalUI

/// Draws the lock, the settings and the activity to PNG files that a person can look at.
extension WindowTests {
    @MainActor @Suite
    struct ScreenSnapshotTests {
        // MARK: Lock

        private func lockPicture(_ name: String, device: FakeDevice = FakeDevice(), backend: any VaultBackend = InMemoryVaultBackend(),
                                 prepare: (AppLock) async throws -> Void = { _ in }) async throws {
            let vault = ConnectionVault(backend: backend)
            if backend is InMemoryVaultBackend { try await vault.setSetting(Data(#"{"isEnabled":true}"#.utf8), for: AppLock.settingKey) }
            let lock = AppLock(vault: vault, authenticator: device.authenticator(), curtain: FakeCurtain(), time: .system)
            await lock.start()
            lock.windowFrontChanged(true)
            try await prepare(lock)
            let size = fittingSize(of: LockView(lock))
            #expect(size.width == LockView.width)
            try await snapshot("lock-\(name)", size: size) { LockView(lock) }
        }

        @Test func lockWindow() async throws {
            try await lockPicture("idle")
            try await lockPicture("unlocking") { lock in
                lock.windowVisibilityChanged(true)
                lock.beginUnlocking()
                try await eventually("the sensor is on") { lock.flow?.phase == .sensing }
            }
            var waiting: Task<DenialReason?, Never>?
            try await lockPicture("agent") { lock in
                lock.windowVisibilityChanged(true)
                waiting = Task { await lock.requestUnlock(for: makePeer(), expiresAt: Date().addingTimeInterval(60)) }
                try await eventually("the sensor is on") { lock.flow?.phase == .sensing }
            }
            waiting?.cancel()
            // A name that is a whole sentence stays in its place.
            try await lockPicture("agent-long-name") { lock in
                lock.windowVisibilityChanged(true)
                let peer = makePeer([AppIdentity.cliName, "claude wants to run a query on Shop staging " + String(repeating: "⸻", count: 56)])
                waiting = Task { await lock.requestUnlock(for: makePeer(), expiresAt: Date().addingTimeInterval(60)) }
                try await eventually("the sensor is on") { lock.flow?.phase == .sensing }
                let height = fittingSize(of: LockView(lock)).height
                waiting?.cancel()
                try await eventually("nobody waits") { lock.requester == nil }
                waiting = Task { await lock.requestUnlock(for: peer, expiresAt: Date().addingTimeInterval(60)) }
                try await eventually("the sensor is on") { lock.requester != nil && lock.flow?.phase == .sensing }
                #expect(fittingSize(of: LockView(lock)).height == height)
            }
            waiting?.cancel()
            let closed = FakeDevice()
            closed.problem = .notAvailable
            for hasPassword in [true, false] {
                try await lockPicture(hasPassword ? "password" : "unavailable", device: closed) { lock in
                    lock.windowVisibilityChanged(true)
                    lock.beginUnlocking()
                    try await eventually("it says why") { lock.flow != nil && lock.flow?.phase != .hidden }
                    guard !hasPassword else { return }
                    lock.flow?.usePassword()
                    try await eventually("macOS asks") { !closed.asking.isEmpty }
                    try closed.answer(.unavailable(.notAvailable))
                    try await eventually("it gives up") { lock.flow?.phase == .ended(.unavailable(.notAvailable)) }
                }
            }
            try await lockPicture("unreadable", backend: BrokenBackend(error: .accessDenied))
        }

        // MARK: Settings

        private func settings(_ folder: URL, policy: String? = nil, device: FakeDevice = FakeDevice(), backend: (any VaultBackend)? = nil) async throws -> AgentSettingsModel {
            let vault = ConnectionVault(backend: backend ?? InMemoryVaultBackend())
            if let policy { try await vault.setSetting(Data(policy.utf8), for: AgentPolicyStore.settingKey) }
            let store = AgentPolicyStore(vault: vault, authenticator: device.authenticator())
            let tool = folder.appending(path: "Maki.app/Contents/Helpers/\(AppIdentity.cliName)")
            try makeFile(at: tool, "#!/bin/sh", isExecutable: true)
            let defaults = try #require(UserDefaults(suiteName: "approval-ui-\(UUID().uuidString)"))
            let model = AgentSettingsModel(store: store, tool: CommandLineTool(executable: tool), home: folder, otherFolders: [], defaults: defaults,
                                           socketPath: "/Users/ada/Library/Application Support/dev.frami.maki/agent.sock")
            await model.load()
            return model
        }

        @Test func agentSettings() async throws {
            let size = CGSize(width: 520, height: 1_120)
            let folder = try TemporaryFolder()
            let model = try await settings(folder.url)
            try await snapshot("settings", size: size) { AgentSettingsView(model) {} }

            let keeper = FakeKeeper([
                StandingApproval(id: UUID(), requester: lastingAgent, level: .delete, connectionName: "Shop production", database: "shop", remaining: .seconds(2_500)),
                StandingApproval(id: UUID(), requester: lastingTerminal, level: .read, connectionName: "Shop staging", database: "shop", remaining: nil),
            ])
            model.connect(to: keeper)
            model.lookAtStanding()
            #expect(model.standing.map(\.end) == ["42 min left", "until it closes"] && model.standing.map(\.what) == ["Can read, update and delete", "Can read"] && model.standing.map(\.who) == ["claude (3998)", "A terminal (zsh 3999)"])
            try await snapshot("settings-standing", size: CGSize(width: 520, height: 1_260)) { AgentSettingsView(model) {} }
            model.endStanding(model.standing[1].id)
            model.endStanding(model.standing[0].id)
            #expect(model.standing.isEmpty)

            model.install(in: model.suggestedFolder)
            for skill in model.skills { model.installSkill(at: skill.id) }
            model.store.connect(to: FakePending())
            for name in [".codex", ".cursor", ".gemini", ".config/opencode", ".cline"] { try FileManager.default.createDirectory(at: folder.url.appending(path: name), withIntermediateDirectories: true) }
            model.lookAtFiles()
            await model.change(.pause) { $0.isPaused = true }
            await model.change(.approval) { $0.approvalTimeout = 60 }
            try await snapshot("settings-paused-installed", size: size) { AgentSettingsView(model) {} }

            let other = try TemporaryFolder(), closed = FakeDevice()
            closed.problem = .notAvailable
            let blocked = try await settings(other.url, device: closed)
            try makeFile(at: blocked.suggestedFolder.appending(path: AppIdentity.cliName), "of someone else")
            blocked.install(in: blocked.suggestedFolder)
            #expect(!blocked.approvesWithTouchID)
            try await snapshot("settings-problems", size: CGSize(width: 520, height: 1_220)) { AgentSettingsView(blocked) {} }

            let unreadable = try await settings(other.url, backend: BrokenBackend(error: .accessDenied))
            try await snapshot("settings-unreadable", size: size) { AgentSettingsView(unreadable) {} }
        }

        @Test func lockSettings() async throws {
            let vault = ConnectionVault(backend: InMemoryVaultBackend())
            let lock = AppLock(vault: vault, authenticator: FakeDevice().authenticator(), curtain: FakeCurtain(), time: .system)
            await lock.start()
            try await snapshot("settings-lock", size: CGSize(width: 520, height: 150)) { Form { Section("Lock") { AppLockSettings(lock) } }.formStyle(.grouped) }
        }

        // MARK: Activity

        private var log: (connections: [ConnectionConfig], records: [AuditRecord]) {
            let shop = makeConnection("Shop production", environment: .production), cache = makeConnection("Sessions", engine: .redis), now = Date()
            let long = "WITH recent AS (\n    SELECT *\n    FROM orders\n    WHERE created_at > now() - interval '7 days'\n)\nSELECT status, count(*), sum(total)\nFROM recent\nGROUP BY status\nORDER BY 2 DESC;"
            func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
            return ([shop, cache], [
                makeRecord(.schema(object: nil), on: shop, outcome: .succeeded(rows: 48), date: ago(60 * 24 * 40)),
                makeRecord(.query(statement: "SELECT * FROM a; DROP TABLE b"), on: shop, outcome: .blocked(reasons: ["Read-only mode runs one statement at a time.", "DROP is not allowed in read-only mode."]), date: ago(300), duration: nil),
                makeRecord(.query(statement: "ALTER USER ada WITH PASSWORD 'hunter2'"), on: shop, outcome: .denied(.deniedByUser), peer: makePeer([AppIdentity.cliName, "codex", "Terminal"]), date: ago(90), duration: nil),
                makeRecord(.query(statement: "HGETALL session:81f2"), on: cache, outcome: .denied(.expired), date: ago(61), duration: nil),
                makeRecord(.query(statement: "SELECT totl FROM orders"), on: shop, outcome: .failed(message: "column \"totl\" does not exist (42703)"), date: ago(12)),
                makeRecord(.schema(object: "public.orders"), on: shop, outcome: .succeeded(rows: 18), date: ago(11)),
                makeRecord(.query(statement: "SELECT pg_sleep(30)"), on: shop, outcome: .denied(.requesterDisconnected), date: ago(5), duration: nil),
                makeRecord(.query(statement: long), on: shop, outcome: .succeeded(rows: 6), reason: "Comparing this week with the last one.", date: ago(1), duration: 1.84),
            ])
        }

        /// The statement is the most useful column, so the space that nothing else needs is for it.
        private func requestColumnWidth(_ model: AgentActivityModel, _ size: CGSize) async throws -> CGFloat {
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AgentActivityView(model).frame(width: size.width, height: size.height))
            func table(in view: NSView?) -> NSTableView? { (view as? NSTableView) ?? view?.subviews.lazy.compactMap(table).first }
            try await eventually("the table is laid out") {
                window.contentView?.layoutSubtreeIfNeeded()
                return (table(in: window.contentView)?.tableColumns.last?.width ?? 0) > 200
            }
            return try #require(table(in: window.contentView)?.tableColumns.last?.width)
        }

        @Test func activity() async throws {
            let size = CGSize(width: 980, height: 560)
            let folder = try TemporaryFolder()
            let history = HistoryStore(url: folder.url.appending(path: "history.sqlite"))
            let empty = AgentActivityModel(history: history)
            await empty.load()
            try await snapshot("activity-empty", size: size) { AgentActivityView(empty) }

            let log = log
            let sink = StoreAuditSink(history: history, connections: StubDirectory(connections: log.connections))
            for record in log.records { await sink.record(record) }
            let model = AgentActivityModel(history: history, sink: sink)
            await model.load()
            try await snapshot("activity-unselected", size: size) { AgentActivityView(model) }
            #expect(try await requestColumnWidth(model, size) > 340)
            for (name, text) in [("succeeded", "WITH recent"), ("failed", "totl"), ("redacted", "ALTER USER"), ("blocked", "DROP TABLE"), ("schema", "Schema of")] {
                model.selection = try #require(model.items.first { $0.entry.statement.contains(text) }).id
                try await snapshot("activity-\(name)", size: size) { AgentActivityView(model) }
            }
            model.searchText = "nothing like this"
            try await eventually("the search ends") { model.items.isEmpty }
            try await snapshot("activity-no-matches", size: size) { AgentActivityView(model) }

            let broken = AgentActivityModel(history: HistoryStore(url: folder.url))
            await broken.load()
            try await snapshot("activity-error", size: size) { AgentActivityView(broken) }
        }
    }
}
