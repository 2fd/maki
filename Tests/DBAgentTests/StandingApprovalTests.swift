import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// What the user approves for a while (APR-9).
struct StandingApprovalTests {
    private static let read = "SELECT 1", update = "UPDATE t SET a = 1 WHERE b = 2", delete = "DELETE FROM t WHERE b = 2"
    private static let statements: [(AgentAction, String)] = [(.read, read), (.update, update), (.delete, delete)]
    private static let claude = PeerAnchor(process: .init(pid: 9, startedAt: 90, path: "/opt/claude"), name: "claude")

    /// The program that sends the next requests.
    private final class Asker: PeerInspecting {
        let anchor: Mutex<PeerAnchor?>
        init(_ anchor: PeerAnchor?) { self.anchor = Mutex(anchor) }
        func identify(_ descriptor: Int32) -> PeerIdentity? { PeerIdentity(chain: StubInspector.peer.chain, anchor: anchor.withLock { $0 }) }
        func process(of descriptor: Int32) -> Int32? { nil }
    }

    private func harness(_ connections: [ConnectionConfig] = [Harness.connection()], _ duration: ApprovalDuration = .hour1, anchor: PeerAnchor? = claude) -> (Harness, Asker) {
        let asker = Asker(anchor), harness = Harness(connections, inspector: asker)
        harness.authority.window.answer { .approved(digest: $0.digest, duration: $0.durations.contains(duration) ? duration : .once) }
        return (harness, asker)
    }

    private func asked(_ harness: Harness) -> Int { harness.authority.window.questions.count }

    @Test func onceIsOnlyOnce() async throws {
        let (harness, _) = harness(.once)
        for count in 1...2 {
            _ = try await harness.query()
            #expect(asked(harness) == count)
        }
        #expect(harness.broker.standingApprovals().isEmpty)
    }

    private func harness(_ duration: ApprovalDuration) -> (Harness, Asker) { harness([Harness.connection()], duration) }

    @Test(arguments: ApprovalDuration.allCases.filter { $0 != .once })
    func itLastsWhatItSays(_ duration: ApprovalDuration) async throws {
        let (harness, _) = harness(duration)
        _ = try await harness.query()
        harness.later.pass((duration.limit ?? .seconds(30 * 86_400)) - .seconds(30))
        _ = try await harness.query("SELECT 2")
        #expect(asked(harness) == 1)
        // Using it does not make it longer.
        harness.later.pass(.seconds(31))
        _ = try await harness.query("SELECT 3")
        #expect(asked(harness) == (duration == .untilQuit ? 1 : 2))
    }

    @Test func theLogTellsThemApart() async throws {
        let (harness, _) = harness()
        _ = try await harness.query()
        _ = try await harness.query("SELECT 2")
        let records = harness.audit.records
        #expect(records.map(\.wasAnswered) == [true, false] && records.map(\.wasAllowed) == [false, true] && records.map(\.wasApprovedBefore) == [false, true])
        #expect(records.map(\.approvedFor) == [.hour1, nil])
        #expect(harness.authority.allowed.withLock { $0 } == [records[1].id])
    }

    /// Another agent, the terminal of the user, a process with the same number, and the same process after it became another program.
    @Test func itIsOnlyForWhoAsked() async throws {
        let (harness, asker) = harness()
        _ = try await harness.query()
        let others: [PeerAnchor?] = [
            PeerAnchor(process: .init(pid: 7, startedAt: 90, path: "/opt/claude"), name: "claude"), PeerAnchor(process: .init(pid: 9, startedAt: 91, path: "/opt/claude"), name: "claude"),
            PeerAnchor(process: .init(pid: 9, startedAt: 90, path: "/bin/zsh"), name: "claude"), nil,
        ]
        for (number, other) in others.enumerated() {
            asker.anchor.withLock { $0 = other }
            harness.authority.window.answer { .approved(digest: $0.digest) }
            _ = try await harness.query()
            #expect(asked(harness) == number + 2)
        }
        // The name can change, and proves nothing.
        asker.anchor.withLock { $0 = PeerAnchor(process: Self.claude.process, name: "other") }
        _ = try await harness.query()
        #expect(asked(harness) == 5)
    }

    @Test func itIsOnlyForThatDatabase() async throws {
        let (harness, _) = harness([Harness.connection(), Harness.connection("other")])
        _ = try await harness.query()
        _ = try await harness.query(on: "other")
        #expect(asked(harness) == 2)
        _ = try await harness.query(database: "payroll")
        #expect(asked(harness) == 3)
        _ = try await harness.query(database: "shop")
        #expect(asked(harness) == 3)
    }

    /// Deleting covers updating and reading, and updating covers reading. Nothing covers what is over it.
    @Test(arguments: AgentAction.allCases)
    func aLevelCoversTheOnesUnderIt(_ level: AgentAction) async throws {
        for (needed, first) in Self.statements where needed <= level {
            let (harness, _) = harness([Harness.connection(access: .readWrite)])
            harness.authority.window.answer { .approved(digest: $0.digest, duration: .hour1, upTo: level) }
            _ = try await harness.query(first)
            harness.authority.window.answer { .approved(digest: $0.digest) }
            for (action, statement) in Self.statements {
                let before = asked(harness)
                _ = try await harness.query(statement)
                #expect(asked(harness) == before + (action <= level ? 0 : 1), "\(action) after approving \(level) in \(first)")
            }
            #expect(harness.broker.standingApprovals().map(\.level) == [level])
            #expect(harness.audit.records.first?.approvedUpTo == level)
        }
    }

    /// Whatever the approval says, what is denied stays so, and what the connection allows is not because of it.
    @Test func theCLIModeStillCounts() async throws {
        let (harness, _) = harness([Harness.connection(access: AgentAccess(read: .allow, update: .ask))])
        _ = try await harness.query(Self.update)
        #expect(await failure { try await harness.query(Self.delete) }?.code == .blockedByPolicy)
        _ = try await harness.query(Self.update)
        _ = try await harness.query(Self.read)
        #expect(asked(harness) == 1)
        let ran = harness.audit.records.filter { $0.outcome == .succeeded(rows: 1) }
        #expect(ran.map(\.wasApprovedBefore) == [false, true, false] && ran.map(\.wasAllowed) == [false, true, true])
    }

    /// The approval for an hour of deleting ends, and the one to read until it quits goes on.
    @Test func aHigherLevelDoesNotTakeAwayALongerOne() async throws {
        let (harness, _) = harness([Harness.connection(access: .readWrite)], .untilQuit)
        _ = try await harness.query()
        harness.authority.window.answer { .approved(digest: $0.digest, duration: .hour1) }
        _ = try await harness.query(Self.delete)
        #expect(harness.broker.standingApprovals().map(\.level) == [.delete, .read])
        harness.later.pass(.seconds(3_601))
        _ = try await harness.query()
        #expect(asked(harness) == 2 && harness.broker.standingApprovals().map(\.level) == [.read])
        // One that lasts as long leaves nothing to the other.
        harness.authority.window.answer { .approved(digest: $0.digest, duration: .untilQuit) }
        _ = try await harness.query(Self.delete)
        #expect(harness.broker.standingApprovals().map(\.level) == [.delete])
    }

    /// The user reads the first statement. Nobody reads the others, so a function that deletes cannot hide in them (MODE-4).
    @Test func whatNobodyReadsCanOnlyRead() async throws {
        let (harness, _) = harness([Harness.connection(access: .readWrite)])
        for _ in 0..<2 { _ = try await harness.query("SELECT wipe() -- why") }
        #expect(asked(harness) == 1)
        #expect(harness.sessions.opened.map(\.purpose) == [.agent(readOnly: false), .agent(readOnly: true)])
        #expect(await harness.sessions.opened[1].session.executed.map(\.text) == ["SELECT wipe()"])
    }

    /// With an approval to delete, what hides in a read needs no more than it has.
    @Test func approvingToDeleteLetsAReadHideIt() async throws {
        let (harness, _) = harness([Harness.connection(access: .readWrite)])
        _ = try await harness.query(Self.delete)
        _ = try await harness.query("SELECT wipe()")
        #expect(asked(harness) == 1 && harness.sessions.opened.last?.purpose == .agent(readOnly: false))
    }

    /// The app cannot write it again, so it does not run alone. The user can still read it and approve it.
    @Test func whatCannotRunAloneAsks() async throws {
        let (harness, _) = harness([Harness.connection(access: .readWrite)]), odd = "SELECT FROM WHERE"
        let alone = Harness([Harness.connection(access: AgentAccess(read: .allow, update: .ask, delete: .ask))])
        let refusal = await failure { try await alone.query(odd) }
        _ = try await harness.query()
        _ = try await harness.query(odd)
        #expect(refusal != nil, "This test needs a statement that is refused without asking")
        #expect(asked(harness) == 2 && harness.audit.records.last?.wasAnswered == true)
    }

    /// Several requests of one agent wait, and one answer is enough. The other agent still needs its own.
    @Test func itCoversTheOnesThatWait() async throws {
        let asker = Asker(Self.claude), harness = Harness([Harness.connection(access: .readWrite)], inspector: asker)
        let first = harness.start("SELECT 1")
        let question = try await harness.authority.window.question()
        let second = harness.start("SELECT 2")
        try await eventually("both wait") { await harness.broker.pending == 2 }
        let change = harness.start(Self.update)
        try await eventually("all wait") { await harness.broker.pending == 3 }
        harness.authority.window.answer(0, .approved(digest: question.digest, duration: .minutes15))
        _ = try await (first.value, second.value)
        #expect(try await harness.authority.window.question(1).operation == .query(statement: Self.update))
        try await harness.authority.approve(1)
        _ = try await change.value
        #expect(asked(harness) == 2)
        #expect(harness.sessions.opened.map(\.purpose).filter { $0 == .agent(readOnly: true) }.count == 1)
    }

    @Test func aChangeInTheConnectionEndsIt() async throws {
        let changes: [@Sendable (inout ConnectionConfig) -> Void] = [{ $0.hosts[0].host = "other.example" }, { $0.agentAccess[.update] = .ask }, { $0.password = "new" }]
        for change in changes {
            let (harness, _) = harness()
            _ = try await harness.query()
            harness.directory.change("shop", change)
            _ = try await harness.query()
            #expect(asked(harness) == 2)
        }
        // What only matters in the app does not.
        let (harness, _) = harness()
        _ = try await harness.query()
        harness.directory.change("shop") { ($0.color, $0.group, $0.approvalDuration) = (.red, "Work", .hours2) }
        _ = try await harness.query()
        #expect(asked(harness) == 1)
    }

    @Test func takingThePermissionAwayWins() async throws {
        let (harness, _) = harness()
        _ = try await harness.query()
        harness.sessions.onOpen { harness.directory.change("shop") { $0.agentAccess = .off } }
        #expect(await failure { try await harness.query() }?.code == .connectionChanged)
        #expect(await harness.sessions.opened[1].session.executed.isEmpty)
    }

    @Test func thePauseEndsThemAll() async throws {
        let (harness, _) = harness()
        _ = try await harness.query()
        harness.policies.change { $0.isPaused = true }
        await harness.broker.denyPending(.agentAccessPaused)
        #expect(harness.broker.standingApprovals().isEmpty)
        harness.policies.change { $0.isPaused = false }
        _ = try await harness.query()
        #expect(asked(harness) == 2)
    }

    /// The finger was on the sensor when the user paused.
    @Test func anAnswerThatCrossesAPauseDoesNotStay() async throws {
        let standing = StandingApprovals(isRunning: { _ in true }), turn = standing.turn
        let scope = try #require(StandingApprovals.Scope(PeerIdentity(chain: [], anchor: Self.claude), on: Harness.connection(), database: nil, .query(statement: Self.read)))
        standing.endAll()
        standing.add(scope, upTo: .read, for: Self.claude, .untilQuit, in: turn)
        #expect(standing.level(of: scope) == nil && standing.all.isEmpty)
        standing.add(scope, upTo: .read, for: Self.claude, .untilQuit, in: standing.turn)
        #expect(standing.level(of: scope) == .read && standing.all.count == 1)
    }

    /// The app asks to unlock first, as always (LOCK-5). After that, what the user approved is still approved.
    @Test func theLockStillAsks() async throws {
        let (harness, _) = harness()
        _ = try await harness.query()
        harness.lock.set(isLocked: true)
        await harness.broker.denyPending(.appLocked)
        harness.lock.window.answer { _ in .deniedByUser }
        #expect(await failure { try await harness.query() }?.code == .appLocked)
        harness.lock.window.answer { _ in nil }
        _ = try await harness.query()
        #expect(asked(harness) == 1 && harness.lock.window.questions.count == 2)
    }

    @Test func someRequestsAreOnlyApprovedOnce() throws {
        let warehouse = ConnectionConfig(name: "Warehouse", engine: .bigquery, alias: "w", service: .bigQuery(BigQueryProject(project: "acme")))
        let peer = PeerIdentity(chain: [], anchor: Self.claude), shop = Harness.connection()
        #expect(StandingApprovals.Scope(peer, on: shop, database: nil, .schema(object: nil)) != nil)
        #expect(StandingApprovals.Scope(peer, on: shop, database: nil, .dump(nil, path: "/a")) == nil)
        #expect(StandingApprovals.Scope(peer, on: warehouse, database: nil, .query(statement: Self.read)) == nil)
        #expect(StandingApprovals.Scope(PeerIdentity(chain: []), on: shop, database: nil, .query(statement: Self.read)) == nil)
    }

    /// The window only offers what counts, and the broker does not trust it.
    @Test func whatWasNotOfferedApprovesNothing() async throws {
        let update = AgentAccess(read: .ask, update: .ask)
        let cases: [(PeerAnchor?, AgentAccess, ApprovalDuration, AgentAction?)] = [
            (nil, .readWrite, .hours2, nil), (Self.claude, update, .hour1, .delete), (Self.claude, update, .hour1, .read), (Self.claude, .readWrite, .once, .delete),
        ]
        for (anchor, access, duration, level) in cases {
            let (harness, _) = harness([Harness.connection(access: access)], anchor: anchor)
            harness.authority.window.answer { .approved(digest: $0.digest, duration: duration, upTo: level) }
            #expect(await failure { try await harness.query(Self.update) } != nil)
            #expect(harness.sessions.opened.isEmpty && harness.audit.records.map(\.outcome) == [.denied(.approvalMismatch)] && harness.broker.standingApprovals().isEmpty)
        }
    }

    @Test func theUserSeesThemAndEndsThem() async throws {
        let (harness, asker) = harness([Harness.connection(), Harness.connection("other")])
        _ = try await harness.query()
        asker.anchor.withLock { $0 = PeerAnchor(process: .init(pid: 5, startedAt: 50), name: "zsh", isTerminal: true) }
        harness.authority.window.answer { .approved(digest: $0.digest, duration: .untilQuit) }
        _ = try await harness.query(on: "other")
        let all = harness.broker.standingApprovals()
        #expect(all.map(\.connectionName) == ["Shop other", "Shop shop"] && all.map(\.requester.name) == ["zsh", "claude"])
        #expect(all[0].remaining == nil && all[1].remaining.map { $0 > .seconds(3_500) && $0 <= .seconds(3_600) } == true)

        harness.broker.endStandingApproval(all[0].id)
        _ = try await harness.query(on: "other")
        #expect(asked(harness) == 3)
        harness.later.end(5)
        #expect(harness.broker.standingApprovals().map(\.requester.name) == ["claude"])
        harness.later.pass(.seconds(3_601))
        #expect(harness.broker.standingApprovals().isEmpty)
    }
}

private extension AgentBroker {
    var pending: Int { get async { await pendingRequests().first { _ in true } ?? 0 } }
}
