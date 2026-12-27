import AppKit
import DBAgent
import DBApprovalUI
import DBCore
import DBDemo
import DBPolicy
import DBStore
import Foundation
import SwiftUI

/// A Mac whose sensor waits for a finger that never comes.
@MainActor
final class StillContext: AuthenticationContext {
    private var continuation: CheckedContinuation<AuthenticationOutcome, Never>?
    let biometryProblem: BiometryProblem?
    let sensorView: NSView? = nil

    init(problem: BiometryProblem? = nil) { biometryProblem = problem }

    func evaluate(_ method: AuthenticationMethod, reason: String) async -> AuthenticationOutcome { await withCheckedContinuation { continuation = $0 } }

    func invalidate() {
        continuation?.resume(returning: .cancelled)
        continuation = nil
    }
}

/// The approval panel, the lock and the activity.
@MainActor
func drawAgents(in studio: Studio) async throws {
    if studio.wants("approval") { try await drawApprovals(in: studio) }
    if studio.wants("lock") {
        // Never started: that would hide the windows of this process and draw over the screen of the user.
        let vault = ConnectionVault(backend: InMemoryVaultBackend()), authenticator = BiometricAuthenticator { StillContext() }
        let lock = AppLock(vault: vault, authenticator: authenticator)
        try await studio.draw("lock") { LockView(lock) }
    }
    if studio.wants("activity") {
        let sink = HistoryStore(url: studio.scratch.appending(path: "activity.sqlite")), audit = StoreAuditSink(history: sink, connections: DemoDirectory())
        for record in sampleActivity { await audit.record(record) }
        try await studio.draw("activity", size: CGSize(width: 980, height: 560)) { AgentActivityView(AgentActivityModel(history: sink, sink: audit)) }
        let empty = AgentActivityModel(history: HistoryStore(url: studio.scratch.appending(path: "empty.sqlite")))
        try await studio.draw("activity-empty", size: CGSize(width: 980, height: 560)) { AgentActivityView(empty) }
    }
}

private struct DemoDirectory: ConnectionDirectory {
    func allConnections() async throws -> [ConnectionConfig] { DemoData.connections + DemoData.services }
}

@MainActor
private func drawApprovals(in studio: Studio) async throws {
    let local = DemoData.connections[0], production = DemoData.connections[2], cache = DemoData.connections[3]
    var writable = production
    writable.agentAccess = .readWrite
    let report = """
        SELECT status, count(*) AS orders, sum(total) AS revenue
        FROM orders
        WHERE created_at >= now() - interval '7 days'
        GROUP BY status
        ORDER BY revenue DESC;
        """
    let long = (["SELECT"] + (1...60).map { "    sum(total) FILTER (WHERE created_at >= date '2026-01-05' + \($0 * 7)) AS week_\($0)," } + ["    count(*)", "FROM orders;"]).joined(separator: "\n")
    let requests: [(String, ApprovalRequest, Int, BiometryProblem?)] = [
        ("read", makeRequest(report, on: production, reason: "Checking whether yesterday’s deploy left orders stuck in “pending”."), 0, nil),
        ("write-production", makeRequest("DELETE FROM sessions;", on: writable, reason: "Clean up old sessions."), 0, nil),
        ("transaction", makeRequest("UPDATE orders SET status = 'paid' WHERE id = 42;", on: writable, reason: "Fix the order of Ada.", transaction: .inside), 0, nil),
        ("no-transaction", makeRequest("VACUUM orders;", on: writable, reason: "Free the space of the deleted orders. VACUUM cannot run in a transaction.", transaction: .declined), 0, nil),
        ("comments", makeRewritten("""
            -- Orders of the last week by status, to see if the deploy of Tuesday left some of them stuck.
            SELECT status, count(*) AS orders, sum(total) AS revenue FROM orders /* only paid ones have a total */
            WHERE created_at >= now() - interval '7 days' GROUP BY status ORDER BY revenue DESC
            """, on: production, reason: "Look for stuck orders."), 0, nil),
        ("waiting", makeRequest("SELECT id, email FROM users LIMIT 20;", on: local), 3, nil),
        ("long", makeRequest(long, on: local, reason: "Weekly revenue."), 0, nil),
        ("hidden-characters", makeRequest("SELECT * FROM users WHERE role = 'admin\u{202E}' -- only guests\u{2066}", on: local), 0, nil),
        ("redis", makeRequest("HGETALL user:42:profile", on: cache), 0, nil),
        ("password", makeRequest("SELECT count(*) FROM orders;", on: production), 0, .lockedOut),
        ("button", makeRequest("SELECT count(*) FROM orders;", on: production), 0, .notAvailable),
    ]
    for (name, request, waiting, problem) in requests {
        let authenticator = BiometricAuthenticator { StillContext(problem: problem) }
        try await studio.draw("approval-\(name)") { ApprovalView(previewing: request, waitingRequests: waiting, authenticator: authenticator) }
    }
    for transfer in transferApprovals() {
        let request = makeRequest(transfer.operation, on: transfer.connection, assessment: transfer.assessment, reason: transfer.reason), authenticator = BiometricAuthenticator { StillContext() }
        try await studio.draw("approval-\(transfer.name)") { ApprovalView(previewing: request, waitingRequests: 0, authenticator: authenticator) }
    }
}

private let peer = PeerIdentity(chain: [
    PeerProcess(pid: 4_003, name: AppIdentity.cliName), PeerProcess(pid: 4_002, name: "zsh"), PeerProcess(pid: 4_001, name: "claude"), PeerProcess(pid: 4_000, name: "Terminal", path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
], workingDirectory: "/Users/ada/dev/shop-api", anchor: PeerAnchor(process: .init(pid: 4_001, startedAt: 1), name: "claude"))

func makeRequest(_ statement: String, on connection: ConnectionConfig, reason: String? = nil, estimate: QueryEstimate? = nil, guarantee: ReadOnlyGuarantee? = nil, transaction: TransactionUse? = nil) -> ApprovalRequest {
    makeRequest(.query(statement: statement), on: connection, assessment: StatementPolicy.assess(statement, engine: connection.engine), reason: reason, estimate: estimate, guarantee: guarantee, transaction: transaction)
}

/// As an agent that can only read sends it (RO-9).
private func makeRewritten(_ statement: String, on connection: ConnectionConfig, reason: String) -> ApprovalRequest {
    let written = (try? ReadRewriter.rewritten(statement, engine: connection.engine)) ?? statement
    let comments = ReadRewriter.comments(in: statement, engine: connection.engine).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    return ApprovalRequest(receivedAt: .now, expiresAt: .now.addingTimeInterval(118), peer: peer, connection: connection, database: connection.database, operation: .query(statement: written),
                           access: .readOnly, assessment: StatementPolicy.assess(written, engine: connection.engine), reason: reason, rowLimit: 1_000, transaction: .inside, comments: comments)
}

private func makeRequest(_ operation: AgentOperation, on connection: ConnectionConfig, assessment: StatementAssessment, reason: String?, estimate: QueryEstimate? = nil,
                         guarantee: ReadOnlyGuarantee? = nil, transaction: TransactionUse? = nil) -> ApprovalRequest {
    ApprovalRequest(receivedAt: .now, expiresAt: .now.addingTimeInterval(118), peer: peer, connection: connection, database: connection.database, operation: operation,
                    access: connection.agentAccess, assessment: assessment, reason: reason, rowLimit: 1_000, estimate: estimate, guarantee: guarantee, transaction: transaction)
}

private var sampleActivity: [AuditRecord] {
    let production = DemoData.connections[2], cache = DemoData.connections[3], edge = DemoData.services[1], warehouse = DemoData.services[4]
    func record(_ minutes: Double, _ connection: ConnectionConfig, _ operation: AgentOperation, _ outcome: AuditOutcome, reason: String? = nil, duration: TimeInterval? = 0.042,
                transfer: AgentTransfer? = nil, usage: AuditRecord.Usage? = nil) -> AuditRecord {
        var record = AuditRecord(id: UUID(), date: .now.addingTimeInterval(-minutes * 60), peer: peer, connectionID: connection.id, connectionName: connection.name, database: connection.database, operation: operation,
                    reason: reason, outcome: outcome, duration: duration, transfer: transfer)
        record.usage = usage
        return record
    }
    let dump = AgentTransfer(path: "/Users/ada/dev/shop-api/orders.dump", format: .postgresCustom, bytes: 4_213_977, objects: 1, items: 48_210, warnings: ["The table “public.refunds” was left out: permission denied."])
    return [
        record(3_000, production, .schema(object: nil), .succeeded(rows: 5)),
        record(300, production, .query(statement: "DROP TABLE sessions"), .blocked(reasons: ["DROP is not allowed in read-only mode."]), duration: nil),
        record(61, cache, .query(statement: "HGETALL user:42:profile"), .denied(.expired), duration: nil),
        record(25, production, .dump(DumpRequest(format: .postgresCustom, objects: [ObjectRef(schema: "public", name: "orders")]), path: "\(dump.path).partial"), .succeeded(rows: dump.items),
               reason: "Copy the orders, to reproduce the bug of the discounts.", duration: 12.4, transfer: dump),
        record(12, production, .query(statement: "SELECT totl FROM orders"), .failed(message: "column \"totl\" does not exist (42703)")),
        record(11, production, .schema(object: "public.orders"), .succeeded(rows: 18)),
        record(5, edge, .query(statement: "SELECT count(*) FROM users"), .succeeded(rows: 1), usage: .init(rowsRead: 184_220)),
        record(3, warehouse, .query(statement: "SELECT status, count(*) FROM shop.orders GROUP BY status"), .succeeded(rows: 4), duration: 2.1,
               usage: .init(estimate: DemoData.estimateWithCost, bytesRead: 11 << 30, bytesBilled: 11 << 30)),
        record(1, production, .query(statement: "SELECT status, count(*) FROM orders GROUP BY status"), .succeeded(rows: 4), reason: "Comparing this week with the last one."),
    ]
}
