import DBCore
import DBDesign
import DBStore
import SwiftUI
import Testing
@testable import DBConnectionsUI

/// Draws every screen and state to PNG files that a person can look at.
extension WindowTests {
    @MainActor @Suite
    struct SnapshotTests {
        private let window = CGSize(width: 860, height: 520)
        private let sheet = CGSize(width: 600, height: 720)

        private var connections: [ConnectionConfig] {
            [
                makeConnection("Local PostgreSQL", host: "localhost", database: "shop_dev", environment: .local),
                makeConnection("Shop production", host: "shop-prod.cluster-c9x2.us-east-1.rds.amazonaws.com", environment: .production, color: .red, group: "Shop"),
                makeConnection("Shop staging", host: "shop-staging.internal", port: 5433, environment: .staging, color: .orange, group: "Shop", access: .readWrite),
                makeConnection("Sessions", engine: .redis, host: "10.0.4.12", database: "2", environment: .production, group: "Shop", access: .off),
                makeConnection("Page cache", engine: .memcached, host: "cache.internal", database: nil, group: "Shop"),
                makeConnection("Analytics", engine: .mongodb, host: "analytics.example.com", database: "events", color: .purple, group: "Data"),
                makeConnection("Billing MariaDB with a long name that does not fit in one line of the list", engine: .mysql, host: "billing.example.com",
                               database: "billing", environment: .staging, group: "Data"),
            ]
        }

        // MARK: Window

        @Test func connectionList() async throws {
            let fixture = try await Fixture(connections)
            fixture.model.selection = try fixture.id("Analytics")
            try await snapshot("connections", size: window) { ConnectionsView(fixture.model).environment(\.controlActiveState, .key) }
            // What the title bar leaves free, and the smallest window.
            try await snapshot("connections-small", size: CGSize(width: 720, height: 420)) { ConnectionsView(fixture.model).safeAreaPadding(.top, 28) }
            fixture.model.copyConnectionString(try fixture.id("Shop staging"))
            fixture.model.searchText = "shop"
            try await snapshot("connections-search", size: window) { ConnectionsView(fixture.model) }
            fixture.model.searchText = "orders"
            try await snapshot("connections-no-results", size: window) { ConnectionsView(fixture.model) }
        }

        @Test func selectedRowsKeepTheirContrast() async throws {
            try await snapshot("row-selected", size: CGSize(width: 600, height: 180)) {
                VStack(spacing: 0) {
                    ForEach(connections.dropFirst().prefix(4)) { connection in
                        ConnectionRow(connection: connection, isSelected: true).padding(.horizontal, Spacing.small)
                            .foregroundStyle(.white)
                            .background(Color.accentColor)
                            .environment(\.backgroundProminence, .increased)
                    }
                }
            }
        }

        @Test func windowWithoutConnections() async throws {
            let empty = try await Fixture()
            await empty.model.load()
            try await snapshot("connections-empty", size: window) { ConnectionsView(empty.model) }
            let failing = try await Fixture()
            failing.vault.error.withLock { $0 = .accessDenied }
            await failing.model.load()
            try await snapshot("connections-error", size: window) { ConnectionsView(failing.model) }
            try await snapshot("connections-drop", size: window) { ConnectionsView(empty.model).overlay { DropHint() } }
        }

        // MARK: Form

        @Test func newConnection() async throws {
            let fixture = try await Fixture(connections)
            let form = try fixture.form()
            try await snapshot("form-empty", size: sheet) { ConnectionForm(form) }
            form.save()
            form.fields.server.port = "99999"
            form.fields.server.usesSSH = true
            form.fields.alias = "Shop DB"
            try await snapshot("form-problems", size: CGSize(width: 600, height: 1320)) { ConnectionForm(form) }
        }

        @Test func pastedConnection() async throws {
            let fixture = try await Fixture(connections)
            let form = try fixture.form()
            form.read("DATABASE_URL=\"postgres://shop_app:p%40ss@db.shop-prod.example.com:6432/shop?sslmode=verify-full&application_name=web&sslpassword=x\"")
            form.runTest()
            await wait(for: "the test") { form.testState != .running }
            try await snapshot("form-pasted", size: CGSize(width: 600, height: 1220)) { ConnectionForm(form) }

            let notes = try await Fixture().form()
            notes.read("mysql://root:pa@ss/word@10.0.0.4:3306/app?ssl-mode=REQUIRED&charset=utf8mb4 mysql://second@host/db")
            try await snapshot("form-notes", size: sheet) { ConnectionForm(notes) }

            let broken = try await Fixture().form()
            broken.read("postgres://ada:hunter2@db.example.com:99999/shop")
            try await snapshot("form-broken-string", size: sheet) { ConnectionForm(broken) }
        }

        @Test func editedConnection() async throws {
            let fixture = try await Fixture(connections)
            fixture.sessions.set {
                $0.openError = .server(ServerError(message: "password authentication failed for user \"ada\"", code: "28P01",
                                                   detail: "Connection matched file \"/etc/postgresql/pg_hba.conf\" line 97.",
                                                   hint: "Check the password, or the authentication method of the server."))
            }
            let form = try fixture.form(editing: "Shop production")
            form.fields.agentAccess = .readWrite
            form.fields.server.usesSSH = true
            form.fields.server.sshHost = "bastion"
            form.runTest()
            await wait(for: "the test") { form.testState != .running }
            try await snapshot("form-edit", size: CGSize(width: 600, height: 1360)) { ConnectionForm(form) }
            fixture.confirms = false
            await form.save().value
            form.cancelTest()
            try await snapshot("form-not-saved", size: sheet) { ConnectionForm(form) }
        }

        @Test func formOfEachEngine() async throws {
            let fixture = try await Fixture(connections)
            for name in ["Analytics", "Sessions", "Page cache"] {
                let form = try fixture.form(editing: name)
                fixture.sessions.set { $0.isStuck = true }
                form.runTest()
                try await snapshot("form-\(form.kind.rawValue)", size: sheet) { ConnectionForm(form) }
                fixture.sessions.set { $0.isStuck = false }
                form.cancel()
            }
        }

        // MARK: Settings

        @Test func settings() async throws {
            let temporary = try TemporarySettings()
            let settings = temporary.settings
            try await snapshot("settings-general", size: CGSize(width: 520, height: 790)) {
                GeneralSettings(settings) { Toggle("Lock with Touch ID", isOn: .constant(false)) } updates: { LabeledContent("Maki 0.2.0") { Button("Check for Updates…") {} } }
            }
            try await snapshot("settings-window", size: CGSize(width: 540, height: 480)) {
                SettingsView(settings) { Toggle("Lock with Touch ID", isOn: .constant(false)) } updates: { LabeledContent("Maki 0.2.0") { Button("Check for Updates…") {} } } agents: { Text("Agents") }
            }
            try await snapshot("settings-editor", size: CGSize(width: 520, height: 420)) { EditorSettings(settings) }
            settings.editorFontName = "Gone Mono"
            settings.editorFontSize = 18
            try await snapshot("settings-editor-missing-font", size: CGSize(width: 520, height: 460)) { EditorSettings(settings) }
        }
    }
}
