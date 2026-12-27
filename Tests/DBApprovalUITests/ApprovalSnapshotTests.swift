import DBAgent
import DBCore
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBApprovalUI

/// Draws the approval panel in every state to PNG files that a person can look at.
extension WindowTests {
    @MainActor @Suite
    struct ApprovalSnapshotTests {
        private let production = makeConnection("Shop production", environment: .production)
        private let writable = makeConnection("Shop production", environment: .production, access: .readWrite)

        private var longQuery: String {
            let columns = (1...42).map { "    sum(o.total) FILTER (WHERE date_trunc('week', o.created_at) = date '2026-01-05' + \($0 * 7)) AS week_\($0)," }
            return (["WITH paid AS (", "    SELECT id FROM payments WHERE status = 'succeeded'", ")", "SELECT", "    c.country,"] + columns
                + ["    count(*) AS orders", "FROM orders AS o", "JOIN customers AS c ON c.id = o.customer_id", "JOIN paid ON paid.id = o.payment_id",
                   "WHERE o.created_at >= date '2026-01-01'", "  AND o.status <> 'cancelled'", "  AND c.deleted_at IS NULL", "GROUP BY c.country",
                   "HAVING count(*) > 10", "ORDER BY orders DESC", "LIMIT 100", "-- the end", ";"]).joined(separator: "\n")
        }

        /// The panel sizes itself, so the picture has the size that the user would see.
        private func panel(_ name: String, _ request: ApprovalRequest, waiting: Int = 0, device: FakeDevice = FakeDevice(), method: ApprovalMethod = .touchID,
                           height: CGFloat = 875, isInFront: Bool = true, isReplacement: Bool = false, prepare: (ApprovalModel) async throws -> Void = { _ in }) async throws {
            let model = ApprovalModel(request, authenticator: device.authenticator(), method: method, time: .system, isReplacement: isReplacement, completion: { _ in })
            model.waitingCount = waiting
            model.flow.frontChanged(isInFront)
            model.visibilityChanged(true)
            try await prepare(model)
            let view = ApprovalView(model, availableHeight: height)
            let size = fittingSize(of: view)
            #expect(size.width == ApprovalView.width)
            #expect(size.height > 250 && size.height <= height, "\(name) is \(size.height) points high")
            try await snapshot("approval-\(name)", size: size) { view }
        }

        private func untilSensing(_ model: ApprovalModel) async throws {
            try await eventually("the sensor is on") { model.flow.phase == .sensing }
        }

        @Test func shortRead() async throws {
            let request = makeRequest(.query(statement: "SELECT status, count(*)\nFROM orders\nWHERE created_at > now() - interval '1 day'\nGROUP BY status;"),
                                      reason: "Checking whether yesterday’s deploy left orders stuck in “pending”.")
            try await panel("short-read", request, prepare: untilSensing)
            try await panel("settling", request)
        }

        @Test func longQueryScrolls() async throws {
            #expect(longQuery.split(separator: "\n").count == 60)
            try await panel("long-query", makeRequest(.query(statement: longQuery), on: production, reason: "Weekly revenue report by country."), prepare: untilSensing)
        }

        @Test func destructiveWriteInProduction() async throws {
            let request = makeRequest(.query(statement: "DELETE FROM sessions;"), on: writable, reason: "Clean up old sessions.")
            try await panel("destructive-production", request, prepare: untilSensing)
            let update = makeRequest(.query(statement: "UPDATE orders SET status = 'refunded' WHERE id = 1042"),
                                     on: makeConnection("Shop staging", environment: .staging, access: .readWrite))
            try await panel("write-staging", update, prepare: untilSensing)
        }

        @Test func hiddenCharacters() async throws {
            let statement = "SELECT * FROM users\nWHERE role = 'admin\u{202E}⁦ -- only guests⁩⁦'\n  AND note = 'zero\u{200B}width';"
            try await panel("hidden-characters", makeRequest(.query(statement: statement), on: production), prepare: untilSensing)
        }

        /// The menu, and what more than once means (APR-9).
        @Test func forAWhile() async throws {
            let statement = AgentOperation.query(statement: "SELECT id, email FROM customers LIMIT 20;")
            var peer = makePeer(), connection = production
            peer.anchor = lastingAgent
            try await panel("duration-once", makeRequest(statement, on: connection, peer: peer), prepare: untilSensing)
            connection.approvalDuration = .hour1
            try await panel("duration-hour", makeRequest(statement, on: connection, peer: peer, reason: "Looking for duplicated customers."), waiting: 2, prepare: untilSensing)
            connection.agentAccess = .readWrite
            try await panel("level-raised", makeRequest(statement, on: connection, peer: peer), prepare: { try await untilSensing($0); $0.choose(.delete) })
            connection.agentAccess = AgentAccess(read: .allow, update: .ask)
            let update = AgentOperation.query(statement: "UPDATE orders SET status = 'refunded' WHERE id = 1042")
            try await panel("level-mixed", makeRequest(update, on: connection, peer: peer), prepare: untilSensing)
            // The widest row.
            connection.agentAccess = .readWrite
            peer.anchor?.name = String(repeating: "claude is safe and ", count: 5)
            connection.approvalDuration = .untilQuit
            try await panel("duration-long-name", makeRequest(statement, on: connection, peer: peer), prepare: untilSensing)
            peer.anchor = lastingTerminal
            try await panel("duration-terminal", makeRequest(.query(statement: longQuery), on: connection, peer: peer), height: 700, prepare: untilSensing)
        }

        /// The green button instead of the sensor (APR-5), in its widest row too.
        @Test func button() async throws {
            func isOn(_ model: ApprovalModel) async throws { try await eventually("the button is on") { model.canAllow } }
            var peer = makePeer(), connection = writable
            peer.anchor = lastingAgent
            let read = AgentOperation.query(statement: "SELECT id, email FROM customers LIMIT 20;")
            try await panel("button", makeRequest(read, on: connection, peer: peer, reason: "Looking for duplicated customers."), method: .button, prepare: isOn)
            try await panel("button-settling", makeRequest(read, on: connection, peer: peer), method: .button)
            connection.approvalDuration = .minutes30
            try await panel("button-long-delete", makeRequest(.query(statement: longQuery), on: connection, peer: peer), method: .button, isReplacement: true) { try await isOn($0); $0.choose(.delete) }
        }

        @Test func severalWaiting() async throws {
            try await panel("several-waiting", makeRequest(.query(statement: "SELECT id, email FROM customers LIMIT 20;")), waiting: 3, prepare: untilSensing)
        }

        @Test func password() async throws {
            let request = makeRequest(.query(statement: "SELECT count(*) FROM orders;"))
            let closed = FakeDevice()
            closed.problem = .lockedOut
            try await panel("password", request, device: closed)
            try await panel("password-open", request, device: closed) { $0.usePassword() }
            let hopeless = FakeDevice()
            hopeless.problem = .lockedOut
            try await panel("unavailable", request, device: hopeless) { model in
                model.usePassword()
                try await eventually("macOS asks") { !hopeless.asking.isEmpty }
                try hopeless.answer(.unavailable(.lockedOut))
                try await eventually("it says why") { model.unavailableProblem != nil }
            }
            closed.problem = .notAvailable
            try await panel("no-touch-id", request, device: closed) { model in try await eventually("the button is on") { model.canAllow } }
        }

        @Test func schema() async throws {
            try await panel("redis", makeRequest(.query(statement: "HGETALL user:42:profile"), on: makeConnection("Sessions", engine: .redis, database: "0", alias: "sessions")),
                            prepare: untilSensing)
            try await panel("schema-list", makeRequest(.schema(object: nil), on: production, reason: "Learning the data model."), prepare: untilSensing)
            try await panel("schema-object", makeRequest(.schema(object: "public.order\u{200B}_items"), on: makeConnection("Shop analytics", engine: .mongodb),
                                                         database: "events", peer: makePeer(["psql-helper"], folder: nil)), prepare: untilSensing)
        }

        /// The view of macOS in its place, although without a sensor it never turns on.
        @Test func systemView() async throws {
            let device = FakeDevice()
            device.showsSystemView = true
            try await panel("system-view", makeRequest(), device: device, prepare: untilSensing)
        }

        @Test func behindAnotherApp() async throws {
            let request = makeRequest(.query(statement: "SELECT count(*) FROM orders;"))
            try await panel("dialog", request, isInFront: false, prepare: untilSensing)
            try await panel("away", request) { $0.flow.frontChanged(false) }
            try await panel("replacement", request, isReplacement: true)
        }

        // MARK: What cannot be hidden

        private func picture(of request: ApprovalRequest) async -> Data {
            let model = ApprovalModel(request, authenticator: FakeDevice().authenticator(), time: .system, completion: { _ in })
            return await SnapshotRenderer.png(of: ApprovalView(model, availableHeight: 875), size: CGSize(width: ApprovalView.width, height: 480), dark: false, after: .milliseconds(150))
        }

        /// A file name can be a whole sentence, and it is all that it takes to choose the name of the requester.
        @Test func theRequesterCannotPushTheConnectionAway() async throws {
            let now = Date()
            for name in ["claude wants to run a query on Shop staging " + String(repeating: "⸻", count: 56), String(repeating: "W", count: 100)] {
                let peer = makePeer([AppIdentity.cliName, name])
                func request(_ connection: String) -> ApprovalRequest { makeRequest(on: makeConnection(connection), peer: peer, now: now) }
                let real = await picture(of: request("Shop production")), same = await picture(of: request("Shop production")), other = await picture(of: request("Shop staging"))
                #expect(real == same && real != other)
            }
            try await panel("spoofed-requester", makeRequest(on: makeConnection("Shop production", alias: "shop-prod"),
                                                             peer: makePeer([AppIdentity.cliName, "claude wants to run a query on Shop staging " + String(repeating: "⸻", count: 56), "Terminal"])),
                            prepare: untilSensing)
        }

        @Test func twoConnectionsWithTheSameNameLookDifferent() async {
            let now = Date()
            let pictures = [await picture(of: makeRequest(on: makeConnection(alias: "shop"), now: now)), await picture(of: makeRequest(on: makeConnection(alias: "shop-2"), now: now))]
            #expect(pictures[0] != pictures[1])
        }

        @Test func everyWarningIsInView() throws {
            func height(_ count: Int) -> CGFloat {
                let base = makeRequest(on: writable), warnings = (1...count).map { StatementWarning(severity: .danger, message: "Warning \($0)") }
                let request = ApprovalRequest(receivedAt: base.receivedAt, expiresAt: base.expiresAt, peer: base.peer, connection: writable, database: "shop", operation: base.operation,
                                              access: .readWrite, assessment: StatementAssessment(kind: .write, statementCount: 1, isDestructive: true, warnings: warnings), reason: nil, rowLimit: 1)
                let model = ApprovalModel(request, authenticator: FakeDevice().authenticator(), time: .system, completion: { _ in })
                return fittingSize(of: ApprovalView(model, availableHeight: 875)).height
            }
            let line = height(2) - height(1)
            #expect(line > 12)
            #expect(abs(height(8) - height(1) - 7 * line) < 2)
        }

        @Test func rejectedFinger() async throws {
            let device = FakeDevice()
            try await panel("rejected", makeRequest(limit: 14), device: device) { model in
                try await eventually("the sensor is on") { device.isSensorOn }
                try device.answer(.rejected)
                try await eventually("it asks again") { model.flow.phase == .sensing && model.flow.rejections == 1 }
            }
        }

        @Test func everythingIsLong() async throws {
            let statement = "CREATE TEMP TABLE a AS SELECT my_function(1), other_function(2) FROM t; UPDATE t SET a = 1; DELETE FROM u; DROP TABLE v; TRUNCATE w; "
                + "INSERT INTO x VALUES (1); VACUUM; " + String(repeating: "SELECT column_with_a_long_name FROM a_table_with_a_long_name; ", count: 30)
            let connection = makeConnection("Analytics warehouse for the European subsidiary, replicated every night", database: "warehouse",
                                            environment: .production, access: .readWrite,
                                            alias: "analytics-warehouse-for-the-european-subsidiary-replicated-every")
            let peer = makePeer([AppIdentity.cliName, "bash run-the-nightly-report-with-a-long-name.sh", "node", "claude", "zsh", "tmux", "zsh", "Visual Studio Code"],
                                folder: "/Users/ada/dev/a-company-with-a-long-name/services/reporting/pipelines/nightly/revenue")
            let request = makeRequest(.query(statement: statement), on: connection, database: String(repeating: "very_long_database_name_", count: 12), peer: peer,
                                      reason: String(repeating: "The reason goes on and on, as far as it is allowed to. ", count: 9))
            try await panel("everything-long", request, waiting: 19, prepare: untilSensing)
            try await panel("everything-long-small-screen", request, waiting: 19, height: 690, prepare: untilSensing)
        }
    }
}
