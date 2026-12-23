import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Windows of files and services, for a person to look at.
extension WindowTests {
    @MainActor @Suite
    struct ServiceSnapshotTests {
        private let tables = [FakeTable.users(140), .users(9, name: "orders"), .users(3, name: "products"), .view()]

        private func fixture(_ service: ConnectionService, _ name: String, safeMode: SafeMode = .off, environment: ConnectionEnvironment = .local, limits: QueryLimits? = nil, rowsRead: Int? = nil,
                             guarantee: ReadOnlyGuarantee = .unchecked) throws -> Fixture {
            let server = FakeServer(tables)
            server.state.withLock { ($0.rowsRead, $0.guarantee) = (rowsRead, guarantee) }
            return try Fixture(server, service, name: name, safeMode: safeMode, environment: environment, rowsPerPage: 50, limits: limits)
        }

        private func window(_ name: String, _ fixture: Fixture) async throws {
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1180, height: 620), dark: dark)
                try await Task.sleep(for: .milliseconds(450))
                try save(window.png(), as: "\(name)-\(dark ? "dark" : "light")")
            }
        }

        private func detail(_ name: String, _ fixture: Fixture, size: CGSize = CGSize(width: 860, height: 420)) async throws {
            try await snapshot(name, size: size, in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func windows() async throws {
            let bigQuery = try fixture(Services.bigQuery, "Warehouse", environment: .production)
            try await bigQuery.open()
            try await window("window-bigquery", bigQuery)
            let file = try fixture(Services.file, "Notes", safeMode: .readOnly, guarantee: .server(reason: "SQLite has the file open only to read, and refuses every statement that does more than that."))
            try await file.open()
            try await window("window-sqlite", file)
        }

        @Test func rowsOfServices() async throws {
            let d1 = try fixture(Services.d1, "Edge", environment: .staging, rowsRead: 1_204_551)
            var rows = d1.server.rows(of: "users")
            rows[1][0] = .decimal("≈9007199254740992")
            d1.server.setRows(rows, of: "users")
            let table = try await d1.open()
            table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 0)))
            try await detail("table-d1", d1)
            try await snapshot("inspector-rounded", size: CGSize(width: 280, height: 260), in: d1.workspace) { InspectorPane() }

            let bigQuery = try fixture(Services.bigQuery, "Warehouse"), view = try await bigQuery.open("active_users")
            await settle()
            try await detail("view-bigquery", bigQuery)
            bigQuery.server.fail(.browse, Services.offer(for: "A view"))
            view.loadRows()
            try await until { view.rowsOffer != nil }
            try await detail("view-bigquery-offer", bigQuery)
            let users = try await bigQuery.open()
            bigQuery.server.fail(.browse, Services.offer(for: "An order"))
            users.sort(by: [SortOrder(column: "email")])
            try await until { users.rowsOffer != nil }
            try await detail("table-bigquery-offer", bigQuery)
        }

        @Test func queriesOfServices() async throws {
            let bigQuery = try fixture(Services.bigQuery, "Warehouse", environment: .production, limits: Services.raised), text = "SELECT country, sum(total)\nFROM `acme-analytics.public.orders`\nGROUP BY country"
            bigQuery.server.state.withLock {
                $0.estimates[text] = QueryEstimate(scan: .atMost(12 << 30), cost: .init(amount: 0.0732), billingProject: "acme-billing", region: "US", kind: .read)
            }
            let query = try await bigQuery.query(text)
            query.runAll()
            try await until { query.confirmation != nil }
            let question = try #require(query.confirmation)
            try await snapshot("confirm-cost", size: CGSize(width: 600, height: 300), in: bigQuery.workspace) { RunConfirmationView(confirmation: question, confirm: {}, cancel: {}) }
            query.cancelConfirmation()

            let low = try fixture(Services.bigQuery, "Warehouse")
            low.server.state.withLock { $0.estimates[text] = QueryEstimate(scan: .atMost(12 << 30), kind: .read) }
            let refused = try await low.query(text)
            try await low.run(refused)
            try await detail("query-over-limit", low)

            let file = try fixture(Services.file, "Notes")
            file.server.fail(.execute, .server(ServerError(message: "The file is in use by another app, which did not let go of it in time. Try again.", code: "SQLITE_BUSY")))
            try await file.run(try await file.query("UPDATE notes SET title = 'Groceries' WHERE id = 4"))
            try await detail("query-busy", file)
            let d1 = try fixture(Services.d1, "Edge", safeMode: .confirmWrites)
            d1.server.answer("SELECT count(*) FROM sessions", ResultSet(columns: [ResultColumn(name: "count(*)", kind: .integer)], rows: [[.int(184_220)]], duration: .milliseconds(41), rowsRead: 184_220))
            try await d1.run(try await d1.query("SELECT count(*) FROM sessions"))
            try await detail("query-d1", d1)
        }

        @Test func fileThatDoesNotOpen() async throws {
            let file = try fixture(Services.file, "Notes")
            file.server.fail(.open, .file("The file is encrypted, or it is not a SQLite database. This app does not open encrypted files."))
            file.workspace.start()
            try await until { if case .failed = file.workspace.link.status { true } else { false } }
            try await detail("file-not-open", file)
        }

        @Test func restoresOfServices() async throws {
            for (name, service, title) in [("restore-d1", Services.d1, "Edge"), ("restore-turso", ConnectionService.libSQL, "Shop"), ("restore-sqlite", Services.file, "Notes")] {
                let fixture = try fixture(service, title), workspace = fixture.workspace, url = fixture.folder.url.appending(path: "notes-2026-12-23.sql")
                try await fixture.start()
                try Data("-- a dump".utf8).write(to: url)
                fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .sqlite, source: "SQLite 3.54.0", objects: ["users", "orders", "products"], items: 1_204))
                let draft = RestoreDraft(url: url, database: "main", services: try #require(fixture.services.transfers), context: workspace.context, transfers: workspace.transfers)
                draft.read()
                try await until { !draft.isReading }
                try await snapshot(name, size: CGSize(width: 580, height: 420), in: workspace) { RestoreView(draft: draft, clipboard: fixture.clipboard) {} }
            }
        }

        @Test func dumpsOfServices() async throws {
            for (name, service, title) in [("dump-d1", Services.d1, "Edge"), ("dump-sqlite", Services.file, "Notes"), ("dump-sqlite-data", Services.file, "Notes"), ("dump-turso", .libSQL, "Shop")] {
                let fixture = try fixture(service, title), workspace = fixture.workspace
                try await fixture.start()
                let draft = DumpDraft(objects: [], database: "main", services: try #require(fixture.services.transfers), context: workspace.context, transfers: workspace.transfers)
                if service == Services.file { draft.format = .sqliteDatabase }
                if name == "dump-sqlite-data" { draft.content = .dataOnly }
                try await snapshot(name, size: CGSize(width: 540, height: 340), in: workspace) { DumpView(draft: draft, clipboard: fixture.clipboard) {} }
            }
        }
    }
}
