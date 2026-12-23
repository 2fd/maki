import DBCore
import DBDesign
import DBStore
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Draws the screens of the queries in every state.
extension WindowTests {
    @MainActor @Suite
    struct QuerySnapshotTests {
        private let sample = """
            -- Customers with orders this month
            SELECT u.id, u.email, count(*) AS orders, sum(o.total) AS spent
            FROM users u
            JOIN orders o ON o.user_id = u.id
            WHERE o.created_at >= date_trunc('month', now())
            GROUP BY u.id
            ORDER BY spent DESC;

            UPDATE orders SET status = 'shipped' WHERE id = 1042;
            """

        private func fixture(_ environment: ConnectionEnvironment = .local, safeMode: SafeMode = .off, engine: Engine = .postgres, rowsPerPage: Int = 50) throws -> Fixture {
            try Fixture(FakeServer([.users(140), .users(9, name: "orders"), .users(3, name: "order_items"), .log(), .view()], others: ["analytics": [], "analytics_staging": []]),
                        engine: engine, safeMode: safeMode, environment: environment, rowsPerPage: rowsPerPage)
        }

        private func report(rows: Int) -> ResultSet {
            let names = ["ana.perez", "li.xiaolong", "omar.haddad", "sofia.rossi", "john.smith"]
            return ResultSet(columns: [ResultColumn(name: "id", typeName: "int8", kind: .integer), ResultColumn(name: "email", typeName: "varchar", kind: .text),
                                       ResultColumn(name: "orders", typeName: "int8", kind: .integer), ResultColumn(name: "spent", typeName: "numeric", kind: .decimal)],
                             rows: (0..<rows).map { [.int(Int64($0 * 7 + 11)), .text("\(names[$0 % 5])\($0)@example.com"), .int(Int64(40 - $0 % 40)), $0 % 9 == 8 ? .null : .decimal("\(9_850 - $0 * 31).40")] },
                             commandTag: "SELECT \(rows)", duration: .milliseconds(184))
        }

        private let size = CGSize(width: 820, height: 520)

        @Test func query() async throws {
            let fixture = try fixture()
            let query = try await fixture.query(sample)
            try await snapshot("query-new", size: size, in: fixture.workspace) { WorkspaceDetail() }
            let first = QueryStatement.split(sample, language: query.language)[0].text
            fixture.server.answer(first, report(rows: 23))
            query.selection = 60..<60
            query.run()
            try await query.settled()
            query.selectedResult?.selection = GridSelection(rows: [2], cell: GridCell(row: 2, column: 1))
            try await snapshot("query-result", size: size, in: fixture.workspace) { WorkspaceDetail() }
            fixture.server.answer(first, report(rows: 80))
            fixture.server.answer("UPDATE orders SET status = 'shipped' WHERE id = 1042", ResultSet(affectedRows: 1, commandTag: "UPDATE 1", duration: .milliseconds(6), notices: ["trigger orders_audit ran"]))
            try await fixture.run(query)
            try await snapshot("query-message", size: size, in: fixture.workspace) { WorkspaceDetail() }
            fixture.workspace.perform(.previousResult)
            try await snapshot("query-truncated", size: size, in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func failures() async throws {
            let fixture = try fixture(.staging)
            let query = try await fixture.query("SELECT * FROM users;\n\nSELECT id, total\nFROM nope\nWHERE total > 100;\n\nSELECT * FROM orders;")
            try await fixture.run(query)
            try await snapshot("query-error", size: size, in: fixture.workspace) { WorkspaceDetail() }
            fixture.workspace.perform(.nextResult)
            try await snapshot("query-skipped", size: CGSize(width: 820, height: 400), in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func running() async throws {
            let fixture = try fixture(.development)
            let query = try await fixture.query("SELECT * FROM users;\nSELECT * FROM orders;\nSELECT * FROM log;")
            fixture.server.hold(.execute).open()
            let gate = fixture.server.hold(.execute)
            query.runAll()
            try await until { fixture.server.calls(.execute) == 2 }
            try await snapshot("query-running", size: size, in: fixture.workspace) { WorkspaceDetail() }
            query.stop()
            gate.open()
            try await query.settled()
            try await snapshot("query-stopped", size: CGSize(width: 820, height: 400), in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func notes() async throws {
            let fixture = try fixture(engine: .mysql, rowsPerPage: 500)
            let query = try await fixture.query("BEGIN; USE analytics; SELECT 1")
            fixture.server.answer("SELECT 1", ResultSet(columns: [ResultColumn(name: "price", typeName: "decimal(10,2)", kind: .decimal)], rows: [[.decimal("10.50")], [.decimal("0.00")]], duration: .seconds(75),
                                                        notices: ["Warning 1292: Truncated incorrect DOUBLE value: '10.50 €'", "Warning 1365: Division by 0", "Warning 1292: Truncated incorrect DOUBLE value: 'n/a'"]))
            try await fixture.run(query)
            try await snapshot("query-notes", size: size, in: fixture.workspace) { WorkspaceDetail() }

            let readOnly = try self.fixture(.production, safeMode: .readOnly)
            let refused = try await readOnly.query("SELECT * FROM users;\nDELETE FROM users WHERE id = 7;")
            try await readOnly.run(refused)
            try await snapshot("query-refused", size: size, in: readOnly.workspace) { WorkspaceDetail() }

            readOnly.workspace.open(HistoryEntry(connectionID: nil, connectionName: "Shop", engine: .postgres, origin: .user, statement: "ALTER USER app PASSWORD '[hidden]'", status: .succeeded))
            readOnly.workspace.selectedTab?.query?.insert("", isCut: true)
            try await snapshot("query-cut", size: CGSize(width: 820, height: 360), in: readOnly.workspace) { WorkspaceDetail() }
        }

        @Test func sheets() async throws {
            let fixture = try fixture(.production, safeMode: .confirmWrites)
            let query = try await fixture.query("SELECT 1;\nDELETE FROM users;\nDROP TABLE order_items;")
            query.runAll()
            try await until { query.confirmation != nil }
            let question = try #require(query.confirmation)
            try await snapshot("query-confirm", size: CGSize(width: 600, height: 340), in: fixture.workspace) { RunConfirmationView(confirmation: question, confirm: {}, cancel: {}) }
            query.cancelConfirmation()
            fixture.workspace.perform(.saveChanges)
            let naming = try #require(fixture.workspace.context.naming)
            try await snapshot("query-name", size: CGSize(width: 380, height: 190), in: fixture.workspace) { QueryNamingView(naming: naming) }
            naming.name = ""
            naming.submit()
            try await until { naming.failure != nil }
            try await snapshot("query-name-error", size: CGSize(width: 380, height: 210), in: fixture.workspace) { QueryNamingView(naming: naming) }
        }

        @Test func exporting() async throws {
            let fixture = try fixture()
            let query = try await fixture.query("SELECT * FROM users")
            try await fixture.run(query)
            fixture.workspace.perform(.export)
            let export = try #require(query.export)
            try await snapshot("query-export", size: CGSize(width: 440, height: 320), in: fixture.workspace) { ExportView(export: export) }
        }

        // MARK: Sidebar

        private func fill(_ fixture: Fixture) async throws {
            for (name, text) in [("Orders by month", "SELECT date_trunc('month', created_at), count(*) FROM orders GROUP BY 1"), ("Customers without orders", "SELECT * FROM users u WHERE NOT EXISTS (SELECT 1 FROM orders o)"),
                                 ("Slow queries of the last seven days in the replica", "SELECT * FROM pg_stat_statements ORDER BY total_exec_time DESC")] {
                try await fixture.savedQueries.save(SavedQuery(connectionID: fixture.workspace.id, engine: .postgres, name: name, text: text))
            }
            let now = Date.now
            let entries: [(Double, HistoryOrigin, String, HistoryStatus, Double?, Int?, String?)] = [
                (3000, .user, "CREATE INDEX CONCURRENTLY orders_created_at_idx ON orders (created_at)", .outcomeUnknown, 61, nil, "The connection dropped."),
                (1500, .agent, "DELETE FROM users WHERE is_active = false", .denied, nil, nil, nil), (1490, .agent, "SELECT count(*) FROM users", .succeeded, 0.031, 1, nil),
                (4, .user, "SELECT * FROM ordrs", .failed, 0.004, nil, "relation \"ordrs\" does not exist"), (3, .user, "SELECT pg_sleep(60)", .cancelled, 12.4, nil, nil),
                (2, .user, "UPDATE orders SET status = 'shipped' WHERE id = 1042", .succeeded, 0.006, 1, nil), (1, .user, "SELECT u.id, u.email, count(*) AS orders FROM users u JOIN orders o ON o.user_id = u.id", .succeeded, 0.184, 1240, nil),
            ]
            for (minutes, origin, statement, status, duration, rows, error) in entries {
                try await fixture.history.record(HistoryEntry(date: now.addingTimeInterval(-minutes * 60), connectionID: fixture.workspace.id, connectionName: "Shop", engine: .postgres, database: "shop",
                                                              origin: origin, statement: statement, status: status, duration: duration, rowCount: rows, errorMessage: error))
            }
        }

        @Test func sidebar() async throws {
            let empty = try fixture()
            try await empty.start()
            let size = CGSize(width: 250, height: 460)
            for section in [WorkspaceModel.SidebarSection.queries, .history] {
                empty.workspace.sidebarSection = section
                try await snapshot("sidebar-\(section)-empty", size: size, in: empty.workspace) { SidebarView() }
            }
            let fixture = try fixture()
            try await fill(fixture)
            try await fixture.start()
            for section in [WorkspaceModel.SidebarSection.queries, .history] {
                fixture.workspace.sidebarSection = section
                try await snapshot("sidebar-\(section)", size: size, in: fixture.workspace) { SidebarView() }
            }
            fixture.workspace.context.history.search = "nothing like this"
            try await until { !fixture.workspace.context.history.entries.isLoading }
            try await snapshot("sidebar-history-no-match", size: size, in: fixture.workspace) { SidebarView() }
        }

        // MARK: Open Quickly

        @Test func palette() async throws {
            let fixture = try fixture()
            try await fill(fixture)
            try await fixture.start()
            fixture.workspace.perform(.openQuickly)
            let size = CGSize(width: 640, height: 460)
            try await snapshot("palette", size: size, in: fixture.workspace) { PaletteLayer() }
            fixture.workspace.palette?.query = "ord"
            fixture.workspace.palette?.move(by: 1)
            try await snapshot("palette-matches", size: size, in: fixture.workspace) { PaletteLayer() }
            fixture.workspace.palette?.query = "zzz"
            try await snapshot("palette-no-match", size: CGSize(width: 640, height: 260), in: fixture.workspace) { PaletteLayer() }
            fixture.workspace.perform(.switchDatabase)
            try await snapshot("palette-databases", size: CGSize(width: 640, height: 300), in: fixture.workspace) { PaletteLayer() }
        }

        // MARK: Window

        @Test func window() async throws {
            let fixture = try fixture(.production, safeMode: .confirmWrites)
            try await fill(fixture)
            try await fixture.open("orders")
            let query = try await fixture.query(sample)
            let first = QueryStatement.split(sample, language: query.language)[0].text
            fixture.server.answer(first, report(rows: 23))
            query.selection = 60..<60
            query.run()
            try await query.settled()
            query.selectedResult?.selection = GridSelection(rows: [2], cell: GridCell(row: 2, column: 1))
            fixture.workspace.sidebarSection = .history
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1280, height: 760), dark: dark)
                try await Task.sleep(for: .milliseconds(500))
                try save(window.png(), as: "query-window-\(dark ? "dark" : "light")")
            }
            fixture.workspace.perform(.openQuickly)
            fixture.workspace.palette?.query = "or"
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 960, height: 600), dark: dark)
                try await Task.sleep(for: .milliseconds(500))
                try save(window.png(), as: "palette-window-\(dark ? "dark" : "light")")
            }
        }
    }
}
