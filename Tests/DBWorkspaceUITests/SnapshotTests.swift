import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Draws every screen and state to PNG files that a person can look at.
extension WindowTests {
    @MainActor @Suite
    struct SnapshotTests {
        private let tables = [FakeTable.users(140), .users(9, name: "orders"), .users(3, name: "order_items"), .users(3, name: "products"), .log(), .view()]

        private func fixture(_ environment: ConnectionEnvironment = .local, safeMode: SafeMode = .off, rowsPerPage: Int = 50) throws -> Fixture {
            try Fixture(FakeServer(tables, others: ["analytics": []]), safeMode: safeMode, environment: environment, rowsPerPage: rowsPerPage)
        }

        /// Edits of every kind over the first rows.
        private func stageSamples(_ fixture: Fixture, _ table: TableTabModel) throws {
            try fixture.edit { try table.commit(.text("nueva.direccion@example.com"), to: GridCell(row: 1, column: 1)) }
            try fixture.edit { try table.commit(.null, to: GridCell(row: 1, column: 7)) }
            fixture.edit { table.deleteRows([3]) }
        }

        @Test func window() async throws {
            let fixture = try fixture(.production)
            try await fixture.open("orders")
            let table = try await fixture.open("users", isPreview: true)
            try stageSamples(fixture, table)
            table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1280, height: 760), dark: dark)
                try await Task.sleep(for: .milliseconds(500))
                try save(window.png(), as: "window-\(dark ? "dark" : "light")")
            }
        }

        @Test func panels() async throws {
            let fixture = try fixture(.staging)
            let table = try await fixture.open("users")
            try stageSamples(fixture, table)
            try await snapshot("sidebar", size: CGSize(width: 240, height: 420), in: fixture.workspace) { SidebarView() }
            try await snapshot("inspector-empty", size: CGSize(width: 280, height: 300), in: fixture.workspace) { InspectorPane() }
            table.select(GridSelection(rows: [0, 1, 2], cell: GridCell(row: 0, column: 1)))
            try await snapshot("inspector-several", size: CGSize(width: 280, height: 300), in: fixture.workspace) { InspectorPane() }
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
            table.drafts.write("twelve", in: 4)
            _ = table.commitDrafts()
            try await snapshot("inspector", size: CGSize(width: 280, height: 860), in: fixture.workspace) { InspectorPane() }
            table.drafts.reset()
            fixture.edit { table.addRow() }
            try await snapshot("inspector-new", size: CGSize(width: 280, height: 700), in: fixture.workspace) { InspectorPane() }
            table.select(GridSelection(rows: [3], cell: GridCell(row: 3, column: 1)))
            try await snapshot("inspector-deleted", size: CGSize(width: 280, height: 700), in: fixture.workspace) { InspectorPane() }
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
            try await snapshot("inspector-json", size: CGSize(width: 280, height: 360), in: fixture.workspace) {
                RowInspector(row: table.inspectedRow, drafts: table.drafts, clipboard: fixture.clipboard, expandedField: 5)
            }
        }

        @Test func filters() async throws {
            let fixture = try fixture(.development)
            let table = try await fixture.open("users")
            fixture.workspace.perform(.toggleFilters)
            table.filter = FilterDraft(conditions: [
                FilterCondition(column: "email", op: .contains, value: "example.com"), FilterCondition(column: "is_active", value: "true"),
                FilterCondition(column: "balance", op: .greaterOrEqual, value: "100", isEnabled: false), FilterCondition(column: "notes", op: .isNotNull),
            ])
            try await snapshot("filters", size: CGSize(width: 760, height: 420), in: fixture.workspace) { WorkspaceDetail() }
            table.filter = FilterDraft(mode: .text, text: "id IN (1")
            table.applyFilter()
            try await until { !table.isLoading }
            try await snapshot("filters-text-error", size: CGSize(width: 760, height: 420), in: fixture.workspace) { WorkspaceDetail() }
            table.filter = FilterDraft(conditions: [FilterCondition(column: "email", value: "nobody")])
            table.applyFilter()
            try await until { !table.isLoading }
            try await snapshot("filters-no-match", size: CGSize(width: 560, height: 420), in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func structure() async throws {
            let fixture = try fixture()
            let table = try await fixture.open("users")
            fixture.workspace.perform(.showStructure)
            for section in StructureView.Section.allCases {
                try await snapshot("structure-\(section)", size: CGSize(width: 820, height: 340), in: fixture.workspace) { StructureView(table: table, section: section) }
            }
        }

        @Test func saving() async throws {
            for (name, mode, environment) in [("save", SafeMode.off, ConnectionEnvironment.local), ("save-confirm", .confirmWrites, .production)] {
                let fixture = try fixture(environment, safeMode: mode)
                let table = try await fixture.open("users")
                try stageSamples(fixture, table)
                let review = try await fixture.review(table)
                try await snapshot(name, size: CGSize(width: 640, height: 340), in: fixture.workspace) { SaveReviewView(review: review, table: table) }
                fixture.server.fail(.apply, mode == .off ? .conflict("Change 2 of 2 matched 0 rows instead of one. Nothing was saved.")
                    : .outcomeUnknown("The connection was lost while saving, so the changes may have been saved or not."))
                review.save()
                try await until { !review.isSaving }
                try await snapshot("\(name)-failed", size: CGSize(width: 640, height: 340), in: fixture.workspace) { SaveReviewView(review: review, table: table) }
            }
        }

        @Test func exporting() async throws {
            let folder = TemporaryFolder()
            let fixture = try fixture()
            let table = try await fixture.open("users")
            fixture.edit { table.addRow() }
            table.select(GridSelection(rows: [0, 1, 2]))
            fixture.workspace.perform(.export)
            let export = try #require(table.export)
            try await snapshot("export", size: CGSize(width: 440, height: 360), in: fixture.workspace) { ExportView(export: export) }
            fixture.saveLocation.url = folder.url.appending(path: "users.csv")
            let gate = fixture.server.hold(.browse)
            export.scope = .all
            export.start()
            try await until { export.isRunning }
            try await snapshot("export-running", size: CGSize(width: 440, height: 200), in: fixture.workspace) { ExportView(export: export) }
            gate.open()
            try await until { !export.isRunning }
            try await snapshot("export-finished", size: CGSize(width: 440, height: 200), in: fixture.workspace) { ExportView(export: export) }
        }

        @Test func states() async throws {
            let server = FakeServer(tables)
            let gate = server.hold(.open)
            let fixture = try Fixture(server, environment: .production)
            fixture.workspace.start()
            try await until { server.calls(.open) == 1 }
            let size = CGSize(width: 640, height: 320)
            try await snapshot("connecting", size: size, in: fixture.workspace) { WorkspaceDetail() }
            gate.open()
            try await until { fixture.workspace.catalog.objects.value != nil }
            try await snapshot("no-tabs", size: size, in: fixture.workspace) { WorkspaceDetail() }
            let slow = server.hold(.browse)
            fixture.workspace.open(fixture.ref("users"), isPreview: true)
            try await until { server.calls(.browse) == 1 }
            try await snapshot("loading", size: size, in: fixture.workspace) { WorkspaceDetail() }
            slow.open()
            server.fail(.browse, .server(ServerError(message: "permission denied for table log", code: "42501", hint: "Ask the owner of the table for access.")))
            fixture.workspace.open(fixture.ref("log"), isPreview: true)
            let log = try fixture.table()
            try await until { log.failure != nil }
            try await snapshot("table-error", size: size, in: fixture.workspace) { WorkspaceDetail() }
            log.retry()
            try await until { !log.isLoading }
            try await snapshot("read-only", size: size, in: fixture.workspace) { WorkspaceDetail() }

            let empty = try Fixture(FakeServer([.users(0)]))
            try await empty.open("users")
            try await snapshot("empty-table", size: size, in: empty.workspace) { WorkspaceDetail() }

            let refused = FakeServer()
            refused.fail(.open, .connection("Could not connect to db.example.com:5432: connection refused."))
            let failed = try Fixture(refused)
            failed.workspace.start()
            try await until { failed.workspace.catalog.objects.failure != nil }
            let login = FakeServer()
            login.fail(.open, .authentication("Password authentication failed for user “app”."))
            let wrong = try Fixture(login)
            wrong.workspace.start()
            try await until { wrong.workspace.catalog.objects.failure != nil }
            try await snapshot("not-connected-login", size: size, in: wrong.workspace) { WorkspaceDetail() }
            try await snapshot("not-connected", size: size, in: failed.workspace) {
                HStack(spacing: 0) {
                    SidebarView().frame(width: 220)
                    WorkspaceDetail()
                }
            }
        }

        /// The toolbar with the addresses of a cloud, a server without a database, and the structure of a table.
        @Test func windows() async throws {
            func draw(_ name: String, _ fixture: Fixture, width: CGFloat = 1280) async throws {
                for dark in [false, true] {
                    let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: width, height: 700), dark: dark)
                    try await Task.sleep(for: .milliseconds(500))
                    try save(window.png(), as: "window-\(name)-\(dark ? "dark" : "light")")
                }
            }
            for name in ["staging", "production"] {
                let cloud = try Fixture(FakeServer(tables), environment: name == "staging" ? .staging : .production)
                var connection = cloud.workspace.connection
                connection.hosts = [HostPort(host: "shop-orders-db.cluster-c9akciq32.\(name).rds.amazonaws.com", port: 5432)]
                cloud.workspace.update(connection)
                let table = try await cloud.open("users")
                table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
                cloud.workspace.perform(.showStructure)
                try await draw("cloud-\(name)", cloud)
                if name == "staging" { try await draw("cloud-narrow", cloud, width: 1000) }
            }
            let empty = try Fixture(FakeServer(tables), engine: .mysql, database: nil)
            try await empty.start()
            try await draw("no-database", empty)
        }

        /// As `uisnap` draws it, without a title bar.
        @Test func windowContent() async throws {
            let fixture = try fixture(.production)
            let table = try await fixture.open("users")
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 5)))
            try await snapshot("window-content", size: CGSize(width: 1280, height: 760), in: fixture.workspace) { WorkspaceView(workspace: fixture.workspace) }
        }

        /// Long names, many tabs and a small window.
        @Test func crowded() async throws {
            let names = ["customer_subscription_renewal_events_archive_2024", "users", "orders", "order_items", "inventory_movements", "payment_provider_webhook_deliveries"]
            let server = FakeServer(names.map { FakeTable.users(1234, name: $0) }, others: ["analytics_warehouse_production": []])
            let fixture = try Fixture(server, safeMode: .readOnly, environment: .development, rowsPerPage: 50)
            try await fixture.start()
            for name in names { fixture.workspace.open(fixture.ref(name), isPreview: false) }
            fixture.workspace.perform(.selectTab(0))
            let table = try fixture.table()
            try await until { !table.isLoading && table.total != .counting }
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 960, height: 520), dark: dark)
                try await Task.sleep(for: .milliseconds(500))
                try save(window.png(), as: "window-crowded-\(dark ? "dark" : "light")")
            }
        }

        @Test func detail() async throws {
            let fixture = try fixture(.staging)
            try await fixture.open("orders")
            let table = try await fixture.open("users", isPreview: true)
            try stageSamples(fixture, table)
            table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
            try await snapshot("detail", size: CGSize(width: 900, height: 480), in: fixture.workspace) { WorkspaceDetail() }
        }
    }
}
