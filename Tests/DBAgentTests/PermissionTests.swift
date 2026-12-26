import DBCore
import Foundation
import Testing
@testable import DBAgent

/// What the CLI mode of a connection does with each request (D2, D3, D4).
struct PermissionTests {
    private static let read = "SELECT 1", update = "UPDATE t SET a = 1 WHERE b = 2", delete = "DELETE FROM t WHERE b = 2"
    private static let cases: [(AgentAccess, String, AgentPermission)] = AgentPermission.allCases.flatMap { r in AgentPermission.allCases.flatMap { u in AgentPermission.allCases.map { AgentAccess(read: r, update: u, delete: $0) } } }
        .filter { $0 != .off }.flatMap { access in zip([read, update, delete], AgentAction.allCases).map { (access, $0, access[$1]) } }

    @Test func eachPermissionDoesWhatItSays() async throws {
        for (access, statement, permission) in Self.cases {
            let harness = Harness([Harness.connection(access: access)])
            harness.authority.approveAll()
            let error = await failure { try await harness.query(statement) }
            let asked = harness.authority.window.questions.count, ran = harness.sessions.opened.count, context = "\(access.summary) \(statement)"
            switch permission {
            case .deny: #expect(error?.code == .blockedByPolicy && error?.code.exitCode == 4 && asked == 0 && ran == 0, "\(context)")
            case .ask: #expect(error == nil && asked == 1 && ran == 1, "\(context)")
            case .allow: #expect(error == nil && asked == 0 && ran == 1, "\(context)")
            }
            let record = try #require(harness.audit.records.first)
            #expect(record.wasAllowed == (permission == .allow) && record.wasAnswered == (permission == .ask), "\(context)")
        }
    }

    /// The log has it before anything is sent, and the requester does not hear that somebody has to approve it.
    @Test func whatIsAllowedLeavesTheSameTrail() async throws {
        let harness = Harness([Harness.connection(access: AgentAccess(read: .allow, update: .allow))]), steps = Recorder<AgentProgress>()
        _ = try await harness.query(Self.update) { steps.add($0) }
        #expect(!steps.values.contains(.waitingForApproval) && steps.values.contains(.running))
        #expect(harness.audit.arrived.withLock { $0 } == [.running, .succeeded(rows: 1)])
        #expect(harness.audit.records.map(\.transaction) == [.inside])
    }

    /// A function that deletes looks like a read. If deleting needs more than reading, the server has to refuse it, and gets what the app wrote (RO-9).
    @Test func aReadThatRunsAloneCannotHideAChange() async throws {
        for (access, isReadOnly) in [(AgentAccess(read: .allow), true), (AgentAccess(read: .allow, update: .allow, delete: .ask), true), (AgentAccess(read: .ask, update: .ask), true),
                                     (AgentAccess(read: .allow, update: .allow, delete: .allow), false), (.readWrite, false)] {
            let harness = Harness([Harness.connection(access: access)])
            harness.authority.approveAll()
            _ = try await harness.query("SELECT wipe() -- why")
            let opened = try #require(harness.sessions.opened.first)
            #expect(opened.purpose == .agent(readOnly: isReadOnly), "\(access.summary)")
            #expect(await opened.session.executed.map(\.text) == [isReadOnly ? "SELECT wipe()" : "SELECT wipe() -- why"], "\(access.summary)")
        }
    }

    @Test func whatMayDeleteSaysWhy() async throws {
        let harness = Harness([Harness.connection(access: AgentAccess(read: .allow, update: .allow))])
        let error = try #require(await failure { try await harness.query("UPDATE t SET a = wipe(a) WHERE b = 2") })
        #expect(error.message.contains("cannot delete") && error.reasons.contains { $0.contains("wipe()") })
        #expect(harness.sessions.opened.isEmpty)
        // It is about the text that has both.
        #expect(await failure { try await harness.query("\(Self.update); \(Self.delete)") }?.code == .blockedByPolicy)
    }

    /// Allowing never skips the pause, the lock, or a change in the connection.
    @Test func theOtherRulesStay() async throws {
        let free = AgentAccess(read: .allow, update: .allow, delete: .allow)
        let paused = Harness([Harness.connection(access: free)], policy: AgentPolicy(isPaused: true))
        #expect(await failure { try await paused.query(Self.delete) }?.code == .agentAccessPaused)
        #expect(paused.sessions.opened.isEmpty)

        let locked = Harness([Harness.connection(access: free)], isLocked: true)
        locked.lock.window.answer { _ in .deniedByUser }
        #expect(await failure { try await locked.query(Self.read) }?.code == .appLocked)
        #expect(locked.sessions.opened.isEmpty)

        let changed = Harness([Harness.connection(access: free)])
        changed.sessions.onOpen { changed.directory.change("shop") { $0.agentAccess[.delete] = .ask } }
        #expect(await failure { try await changed.query(Self.delete) }?.code == .connectionChanged)
        #expect(await changed.sessions.opened[0].session.executed.isEmpty)
    }

    @Test func theAppKnowsWhatRunsWithoutAsking() async throws {
        let harness = Harness([Harness.connection(access: AgentAccess(read: .allow))])
        _ = try await harness.query(Self.read)
        _ = await failure { try await harness.query(Self.update) }
        #expect(harness.authority.allowed.withLock { $0 } == [harness.audit.records[0].id])
    }

    /// BigQuery knows better what a statement does.
    @Test func whatTheServiceSaysCounts() async throws {
        let warehouse = ConnectionConfig(name: "Warehouse", engine: .bigquery, alias: "shop", agentAccess: AgentAccess(read: .allow, update: .allow), service: .bigQuery(BigQueryProject(project: "acme")))
        let harness = Harness([warehouse])
        for (statement, kind) in [("SELECT 1", StatementKind.write), ("INSERT INTO d.t (a) VALUES (1)", .schemaChange)] {
            harness.sessions.onEstimate { _ in QueryEstimate(scan: .atMost(1), billingProject: "acme", region: "EU", kind: kind, statementType: "SCRIPT") }
            #expect(await failure { try await harness.query(statement) }?.code == .blockedByPolicy, "\(statement)")
        }
        for opened in harness.sessions.opened { #expect(await opened.session.executed.isEmpty) }
    }
}
