import DBAgent
import DBApprovalUI
import DBConnectionsUI
import DBCore
import DBDemo
import DBPolicy
import DBWorkspaceUI
import Foundation
import SwiftUI

private let file = DemoData.services[0], d1 = DemoData.services[1], turso = DemoData.services[2], bigQuery = DemoData.services[3], bigQueryUS = DemoData.services[4]

/// Files, D1, Turso and BigQuery, where they are different from a server.
@MainActor
func drawServices(in studio: Studio) async throws {
    if studio.wants("services-connections") {
        let model = try await makeConnections(DemoData.connections + DemoData.services)
        model.searchText = "s"
        model.selection = d1.id
        try await studio.draw("services-connections", size: CGSize(width: 860, height: 760)) { ConnectionsView(model) }
    }
    if studio.wants("services-form") {
        for (name, connection) in [("sqlite", file), ("d1", d1), ("turso", turso), ("bigquery", bigQuery)] {
            let model = try await makeConnections(DemoData.services)
            model.edit(connection.id)
            if let form = model.form { try await studio.draw("services-form-\(name)", size: CGSize(width: 600, height: 1_100)) { ConnectionForm(form) } }
        }
    }
    if studio.wants("services-window") { try await drawWindows(in: studio) }
    if studio.wants("services-dump") { try await drawSheet("services-dump", .dump, on: file, in: studio) }
    if studio.wants("services-approval") { try await drawApprovals(in: studio) }
}

@MainActor
private func drawWindows(in studio: Studio) async throws {
    let size = CGSize(width: 1280, height: 780)
    var readOnly = file
    readOnly.safeMode = .readOnly
    let local = try await makeWorkspace(readOnly, in: studio)
    local.open(ObjectRef(name: "users"))
    try await studio.drawWindow("services-window-sqlite", size: size, WorkspaceView(workspace: local))
    local.close()

    // Nobody counted the rows, and the page says how many it read.
    let edge = try await makeWorkspace(d1, in: studio)
    edge.open(ObjectRef(name: "users"))
    try await studio.drawWindow("services-window-d1", size: size, WorkspaceView(workspace: edge)) { window in
        try window.focusTable("Rows of users")
        window.pressDown(times: 2)
    }
    edge.close()

    // With a higher limit than the usual one, the window asks before it runs.
    var usual = bigQueryUS
    usual.limits = nil
    let warehouse = try await makeWorkspace(usual, in: studio)
    warehouse.newQuery(text: """
        SELECT *
        FROM shop.products
        WHERE is_active;
        """)
    warehouse.perform(.runAll)
    try await studio.drawWindow("services-window-bigquery", size: size, WorkspaceView(workspace: warehouse))
    warehouse.open(ObjectRef(schema: "shop", name: "order_summaries", kind: .view))
    try await studio.drawWindow("services-window-bigquery-view", size: size, WorkspaceView(workspace: warehouse))
    warehouse.close()

    var limited = bigQueryUS
    limited.limits = QueryLimits(bytesPerQuery: 1 << 20)
    let strict = try await makeWorkspace(limited, in: studio, behavior: DemoBehavior(estimate: DemoData.estimateWithCost))
    strict.newQuery(text: "SELECT * FROM shop.orders;")
    strict.perform(.runAll)
    try await studio.drawWindow("services-window-bigquery-limit", size: size, WorkspaceView(workspace: strict))
    strict.close()
}

/// What each service adds to the panel: the cost, and who stops the changes (BQ-2, D14).
@MainActor
private func drawApprovals(in studio: Studio) async throws {
    let report = """
        SELECT status, count(*) AS orders, sum(total) AS revenue
        FROM shop.orders
        WHERE placed_at >= TIMESTAMP '2026-12-01'
        GROUP BY status;
        """
    let byServer = ReadOnlyGuarantee.server(reason: "BigQuery refuses changes: this session can only read.")
    let requests: [(String, ApprovalRequest)] = [
        ("bigquery", makeRequest(report, on: bigQueryUS, reason: "Compare December with the same month of last year.", estimate: DemoData.estimateWithCost, guarantee: byServer)),
        ("bigquery-unknown", makeRequest(report, on: bigQuery, reason: "Compare December with the same month of last year.", estimate: DemoData.estimateWithoutCost, guarantee: byServer)),
        ("d1", makeRequest("SELECT id, email FROM users WHERE created_at >= '2026-12-01' LIMIT 20;", on: d1, reason: "Find who signed up this month.",
                           guarantee: .app(reason: "This app blocks changes. The token can also write, so Cloudflare does not."))),
        ("sqlite", makeRequest("SELECT count(*) FROM orders;", on: file, guarantee: .server(reason: "SQLite refuses changes: the file is open only to read."))),
    ]
    for (name, request) in requests {
        let authenticator = BiometricAuthenticator { StillContext() }
        try await studio.draw("services-approval-\(name)") { ApprovalView(previewing: request, waitingRequests: 0, authenticator: authenticator) }
    }
}
