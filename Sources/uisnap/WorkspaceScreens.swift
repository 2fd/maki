import DBCore
import DBDemo
import DBStore
import DBWorkspaceUI
import Foundation
import SwiftUI

private let windowSize = CGSize(width: 1280, height: 780)

/// A workspace over the demo data, with files of its own.
@MainActor
func makeWorkspace(_ connection: ConnectionConfig, in studio: Studio, behavior: DemoBehavior = DemoBehavior(), transfers: TransferServices? = nil) async throws -> WorkspaceModel {
    let folder = studio.scratch.appending(path: UUID().uuidString, directoryHint: .isDirectory), database = folder.appending(path: "history.sqlite")
    let services = WorkspaceServices(provider: DemoSessionProvider(behavior: behavior), settings: makeSettings(), history: HistoryStore(url: database),
                                     savedQueries: SavedQueriesStore(url: database), drafts: DraftStore(folder: folder.appending(path: "drafts", directoryHint: .isDirectory)), transfers: transfers, editConnection: { _ in })
    let workspace = WorkspaceModel(connection: connection, services: services)
    workspace.start()
    try await Task.sleep(for: .milliseconds(200))
    return workspace
}

private extension ObjectRef {
    static let users = ObjectRef(schema: "public", name: "users"), orders = ObjectRef(schema: "public", name: "orders")
}

/// Tables of PostgreSQL and MySQL: rows, filters, changes and structure.
@MainActor
func drawTables(in studio: Studio) async throws {
    if studio.wants("table") {
        let local = try await makeWorkspace(DemoData.connections[0], in: studio)
        local.open(.users)
        try await studio.drawWindow("table", size: windowSize, WorkspaceView(workspace: local)) { window in
            try window.focusTable("Rows of users")
            window.pressDown(times: 3)
        }
        local.perform(.toggleFilters)
        try await studio.drawWindow("table-filters", size: windowSize, WorkspaceView(workspace: local))
        local.perform(.toggleFilters)
        try await studio.drawWindow("table-changes", size: windowSize, WorkspaceView(workspace: local)) { window in
            try window.focusTable("Rows of users")
            window.pressDown()
            local.perform(.deleteRows)
            window.pressDown()
            local.perform(.duplicateRows)
            local.perform(.addRow)
        }
        local.close()

        let production = try await makeWorkspace(DemoData.connections[2], in: studio)
        production.open(.orders)
        try await studio.drawWindow("table-production", size: windowSize, WorkspaceView(workspace: production)) { window in
            try window.focusTable("Rows of orders")
            window.pressDown(times: 2)
        }
        production.perform(.showStructure)
        try await studio.drawWindow("table-structure", size: windowSize, WorkspaceView(workspace: production))
        production.close()

        let mysql = try await makeWorkspace(DemoData.connections[5], in: studio)
        mysql.open(ObjectRef(name: "products"))
        try await studio.drawWindow("table-mysql", size: windowSize, WorkspaceView(workspace: mysql))
        mysql.close()
    }
    if studio.wants("window") {
        let idle = try await makeWorkspace(DemoData.connections[1], in: studio)
        try await studio.drawWindow("window-no-tabs", size: windowSize, WorkspaceView(workspace: idle))
        idle.perform(.openQuickly)
        try await studio.drawWindow("window-open-quickly", size: windowSize, WorkspaceView(workspace: idle))
        idle.close()

        if let connection = DemoData.connections.first(where: \.agentAccess.isDangerous) {
            let dangerous = try await makeWorkspace(connection, in: studio)
            try await studio.drawWindow("window-dangerous", size: windowSize, WorkspaceView(workspace: dangerous))
            dangerous.close()
        }

        let refused = DBError.connection("Could not connect to replica.analytics.example.com:5432: connection refused.")
        let broken = try await makeWorkspace(DemoData.connections[10], in: studio, behavior: DemoBehavior(failures: [.connect: refused]))
        try await studio.drawWindow("window-not-connected", size: windowSize, WorkspaceView(workspace: broken))
        broken.close()
        let slow = try await makeWorkspace(DemoData.connections[10], in: studio, behavior: DemoBehavior(delays: [.connect: .seconds(60)]))
        try await studio.drawWindow("window-connecting", size: windowSize, WorkspaceView(workspace: slow))
        slow.close()
    }
}

/// The query editor and its results.
@MainActor
func drawQueries(in studio: Studio) async throws {
    guard studio.wants("query") else { return }
    let workspace = try await makeWorkspace(DemoData.connections[1], in: studio)
    workspace.newQuery(text: """
        -- Revenue by status
        SELECT status, count(*) AS orders, sum(total) AS revenue
        FROM orders
        GROUP BY status
        ORDER BY revenue DESC;

        SELECT * FROM users LIMIT 40;
        """)
    workspace.perform(.runAll)
    try await studio.drawWindow("query", size: windowSize, WorkspaceView(workspace: workspace)) { _ in workspace.perform(.previousResult) }
    workspace.newQuery(text: "SELECT id, total\nFROM ordres\nWHERE total > 100;")
    workspace.perform(.runAll)
    try await studio.drawWindow("query-error", size: windowSize, WorkspaceView(workspace: workspace))
    workspace.close()
}

/// Redis, Memcached and MongoDB.
@MainActor
func drawKeysAndDocuments(in studio: Studio) async throws {
    if studio.wants("keys") {
        let redis = try await makeWorkspace(DemoData.connections[3], in: studio)
        redis.openKey("user:4:profile")
        try await studio.drawWindow("keys-hash", size: windowSize, WorkspaceView(workspace: redis))
        redis.openKey("cache:product:7")
        try await studio.drawWindow("keys-string", size: windowSize, WorkspaceView(workspace: redis))
        redis.openKey("events:orders")
        try await studio.drawWindow("keys-stream", size: windowSize, WorkspaceView(workspace: redis))
        redis.newQuery(text: "HGETALL user:4:profile")
        redis.perform(.runAll)
        try await studio.drawWindow("keys-console", size: windowSize, WorkspaceView(workspace: redis))
        redis.close()
        let memcached = try await makeWorkspace(DemoData.connections[4], in: studio)
        memcached.perform(.showStatistics)
        try await studio.drawWindow("keys-memcached", size: windowSize, WorkspaceView(workspace: memcached))
        memcached.close()
    }
    if studio.wants("documents") {
        let mongo = try await makeWorkspace(DemoData.connections[7], in: studio)
        mongo.open(ObjectRef(name: "customers", kind: .collection))
        try await studio.drawWindow("documents-grid", size: windowSize, WorkspaceView(workspace: mongo)) { window in
            try window.focusTable("Documents of customers")
            window.pressDown(times: 2)
        }
        mongo.perform(.showDocuments)
        try await studio.drawWindow("documents-json", size: windowSize, WorkspaceView(workspace: mongo))
        mongo.close()
    }
}
