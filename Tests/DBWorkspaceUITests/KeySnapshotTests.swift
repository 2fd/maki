import DBCore
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Draws the screens of Redis and Memcached in every state.
extension WindowTests {
    @MainActor @Suite
    struct KeySnapshotTests {
        private let sidebar = CGSize(width: 320, height: 520)
        private let detail = CGSize(width: 820, height: 440)

        @Test func browser() async throws {
            let server = FakeServer.shopKeys()
            let fixture = try await Fixture.keys(server)
            try await fixture.openKey("user:4:cart")
            fixture.keys.expandedGroups = ["user", "user:4", "session"]
            try await snapshot("keys-browser", size: sidebar, in: fixture.workspace) { SidebarView() }
            try await snapshot("keys-browser-narrow", size: CGSize(width: 200, height: 320), in: fixture.workspace) { SidebarView() }
            fixture.keys.text = "sess"
            try await snapshot("keys-search-pending", size: CGSize(width: 320, height: 240), in: fixture.workspace) { SidebarView() }
            try await fixture.search("cart")
            try await snapshot("keys-search", size: CGSize(width: 320, height: 320), in: fixture.workspace) { SidebarView() }
            try await fixture.search("nothing*")
            try await snapshot("keys-no-match", size: CGSize(width: 320, height: 320), in: fixture.workspace) { SidebarView() }
        }

        @Test func pages() async throws {
            var keys: [String: FakeKey] = [:]
            for id in 0..<12_345 { keys["\(["cache:product", "session", "user"][id % 3]):\(id)"] = .text("value \(id)", ttl: id % 2 == 0 ? .seconds(id * 60 + 40) : nil) }
            let server = FakeServer.keys(keys)
            let fixture = try await Fixture.keys(server)
            try await snapshot("keys-more", size: CGSize(width: 320, height: 300), in: fixture.workspace) { SidebarView() }
            let gate = server.hold(.scanKeys)
            fixture.keys.loadAll()
            try await snapshot("keys-loading-more", size: CGSize(width: 320, height: 300), in: fixture.workspace) { SidebarView() }
            gate.open()
            try await until { !fixture.keys.isLoading }
            server.fail(.scanKeys, .server(ServerError(message: "LOADING Redis is loading the dataset in memory", code: "LOADING")))
            fixture.keys.reload()
            try await until { !fixture.keys.isLoading }
            try await snapshot("keys-reload-failed", size: CGSize(width: 320, height: 300), in: fixture.workspace) { SidebarView() }
            let slow = server.hold(.scanKeys)
            fixture.keys.reset()
            fixture.keys.reload()
            try await snapshot("keys-loading", size: CGSize(width: 320, height: 300), in: fixture.workspace) { SidebarView() }
            slow.open()
        }

        @Test func types() async throws {
            let fixture = try await Fixture.keys(environment: .staging)
            for (name, row) in [("config:maintenance", nil), ("session:\(String(7_919_333, radix: 16))", nil), ("user:3:profile", 1), ("queue:emails", 0), ("online:users", nil), ("leaderboard:weekly", nil), ("events:orders", 2)] as [(String, Int?)] {
                let key = try await fixture.openKey(name)
                if let row { key.selection = GridSelection(rows: [row], cell: GridCell(row: row, column: 1)) }
                try await snapshot("key-\(key.type)\(key.isJSON ? "-json" : "")", size: detail, in: fixture.workspace) {
                    HStack(spacing: 0) {
                        WorkspaceDetail()
                        Hairline(axis: .vertical)
                        InspectorPane().frame(width: 260)
                    }
                }
            }
        }

        @Test func values() async throws {
            let long = String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 40)
            let server = FakeServer.keys([
                "json": .text(#"{"id":1042,"customer":{"name":"Ana Pérez","tags":["vip","beta"]},"total":"149.50"}"#, ttl: .seconds(899)), "binary": FakeKey(rows: [[.bytes(Data((0..<200).map { UInt8($0 * 7 % 256) }))]], attributes: ["encoding": "raw"]),
                "empty": .text(""), "text": .text(long), "tenant:acme-corporation-international:customer:000000000000000042:shopping-cart:last-seen": .text("1"),
                "module": FakeKey(type: .other, rows: [], attributes: ["type": "TSDB-TYPE"]),
            ])
            let fixture = try await Fixture.keys(server)
            let json = try await fixture.openKey("json")
            json.showsBytes = true
            try await snapshot("key-hex", size: detail, in: fixture.workspace) { WorkspaceDetail() }
            json.showsBytes = false
            fixture.workspace.perform(.edit)
            try await snapshot("key-edit-json", size: detail, in: fixture.workspace) { WorkspaceDetail() }
            fixture.workspace.perform(.discardChanges)
            let text = try await fixture.openKey("text")
            fixture.workspace.perform(.edit)
            text.draft = long + "Changed."
            try await snapshot("key-edit-text", size: detail, in: fixture.workspace) { WorkspaceDetail() }
            text.discardChanges()
            for name in ["binary", "empty", "module"] {
                try await fixture.openKey(name)
                try await snapshot("key-\(name)", size: detail, in: fixture.workspace) { WorkspaceDetail() }
            }
            try await fixture.openKey("tenant:acme-corporation-international:customer:000000000000000042:shopping-cart:last-seen")
            try await snapshot("key-long-name", size: CGSize(width: 480, height: 300), in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func states() async throws {
            let server = FakeServer.shopKeys()
            let fixture = try await Fixture.keys(server, safeMode: .readOnly, environment: .production)
            let size = CGSize(width: 640, height: 300)
            try await snapshot("keys-no-tabs", size: size, in: fixture.workspace) { WorkspaceDetail() }
            let gate = server.hold(.readKey)
            fixture.workspace.openKey("motd")
            try await snapshot("key-loading", size: size, in: fixture.workspace) { WorkspaceDetail() }
            gate.open()
            server.fail(.readKey, .server(ServerError(message: "this user has no permissions to run the 'get' command", code: "NOPERM")))
            try await fixture.openKey("config:maintenance")
            try await snapshot("key-error", size: size, in: fixture.workspace) { WorkspaceDetail() }
            try await fixture.openKey("gone")
            try await snapshot("key-missing", size: size, in: fixture.workspace) { WorkspaceDetail() }
            try await fixture.openKey("feature:flags")
            try await snapshot("key-read-only", size: size, in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func questions() async throws {
            let fixture = try await Fixture.keys(environment: .production)
            func draw(_ name: String, _ change: KeyChange, height: CGFloat) async throws {
                try await snapshot("key-change-\(name)", size: CGSize(width: change.isWide ? 560 : 440, height: height), in: fixture.workspace) { KeyChangeView(change: change) }
                fixture.workspace.context.keyChange = nil
            }
            let session = try await fixture.openKey("session:\(String(7_919_333, radix: 16))")
            fixture.workspace.perform(.edit)
            session.draft = #"{"user_id":1,"csrf":"example-1""#
            fixture.workspace.perform(.saveChanges)
            try await draw("value", try fixture.question(), height: 360)
            session.discardChanges()
            fixture.workspace.perform(.setExpiration)
            try await draw("expiration", try fixture.question(), height: 240)
            fixture.workspace.perform(.setExpiration)
            let wrong = try fixture.question()
            wrong.amount = "0"
            try await draw("expiration-problem", wrong, height: 260)
            fixture.workspace.perform(.renameKey)
            try await draw("rename", try fixture.question(), height: 220)
            fixture.workspace.perform(.deleteKey)
            let deletion = try fixture.question()
            try await draw("delete", deletion, height: 180)
            fixture.workspace.context.keyChange = deletion
            let gate = fixture.server.hold(.mutate)
            deletion.submit()
            try await until { fixture.server.calls(.mutate) == 1 }
            try await draw("saving", deletion, height: 180)
            gate.open()
            let hash = try await fixture.openKey("user:3:profile")
            hash.selection = GridSelection(rows: [4], cell: GridCell(row: 4, column: 1))
            fixture.workspace.perform(.edit)
            try await draw("field", try fixture.question(), height: 300)
            fixture.workspace.perform(.addRow)
            let new = try fixture.question()
            (new.name, new.fieldValue) = ("plan", "business")
            try await fixture.submit(new)
            try await draw("new-field-failed", new, height: 420)
            fixture.workspace.perform(.deleteRows)
            try await draw("delete-field", try fixture.question(), height: 180)
        }

        @Test func confirmingWrites() async throws {
            let fixture = try await Fixture.keys(safeMode: .confirmWrites)
            try await fixture.openKey("config:maintenance")
            fixture.workspace.perform(.renameKey)
            let change = try fixture.question()
            change.name = "config:banner"
            try await snapshot("key-change-confirm", size: CGSize(width: 440, height: 240), in: fixture.workspace) { KeyChangeView(change: change) }
        }

        @Test func memcached() async throws {
            let server = FakeServer.keys(["product:1": .text(#"{"id":1}"#, ttl: .seconds(300), attributes: ["flags": "2", "cas": "4711"])], allowsListing: false)
            let general = [("pid", "1"), ("uptime", "1220350"), ("time", "1766400000"), ("version", "1.6.39"), ("curr_connections", "12"), ("max_connections", "1024"), ("cmd_get", "934120"), ("get_hits", "901233"), ("get_misses", "32887"),
                           ("bytes", "48234496"), ("limit_maxbytes", "67108864"), ("curr_items", "18234"), ("total_items", "209811"), ("evictions", "0"), ("threads", "4")]
            server.answer("stats", ResultSet(columns: [ResultColumn(name: "name"), ResultColumn(name: "value")], rows: general.map { [.text($0), .text($1)] }))
            let fixture = try await Fixture.keys(server, engine: .memcached)
            try await snapshot("memcached-no-list", size: CGSize(width: 320, height: 320), in: fixture.workspace) { SidebarView() }
            try await snapshot("memcached-no-tabs", size: CGSize(width: 640, height: 300), in: fixture.workspace) { WorkspaceDetail() }
            try await fixture.search("product:1")
            try await snapshot("memcached-exact", size: CGSize(width: 320, height: 240), in: fixture.workspace) { SidebarView() }
            try await snapshot("memcached-key", size: detail, in: fixture.workspace) {
                HStack(spacing: 0) {
                    WorkspaceDetail()
                    Hairline(axis: .vertical)
                    InspectorPane().frame(width: 260)
                }
            }
            try await fixture.search("product:2")
            try await snapshot("memcached-not-found", size: CGSize(width: 320, height: 320), in: fixture.workspace) { SidebarView() }
            fixture.workspace.perform(.showStatistics)
            guard case .statistics(let statistics)? = fixture.workspace.selectedTab?.content else { throw Failure("There are no statistics on screen.") }
            try await until { !statistics.entries.isLoading }
            try await snapshot("memcached-statistics", size: detail, in: fixture.workspace) { WorkspaceDetail() }
            try await snapshot("memcached-statistics-narrow", size: CGSize(width: 430, height: 440), in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func window() async throws {
            let fixture = try await Fixture.keys(environment: .production)
            try await fixture.openKey("config:maintenance")
            let key = try await fixture.openKey("user:4:profile")
            key.selection = GridSelection(rows: [4], cell: GridCell(row: 4, column: 1))
            fixture.keys.expandedGroups = ["user", "user:4"]
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1280, height: 720), dark: dark)
                try await Task.sleep(for: .milliseconds(500))
                try save(window.png(), as: "keys-window-\(dark ? "dark" : "light")")
            }
        }
    }
}
