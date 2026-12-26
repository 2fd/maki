import DBCore
import Foundation
import Synchronization

/// Something that the user approved for a while (APR-9), for the user to see it and end it.
public struct StandingApproval: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let requester: PeerAnchor
    /// It covers this action and the ones before it.
    public let level: AgentAction
    public let connectionName: String
    public let database: String?
    /// `nil` until the requester quits.
    public let remaining: Duration?

    public init(id: UUID, requester: PeerAnchor, level: AgentAction, connectionName: String, database: String?, remaining: Duration?) {
        self.id = id
        self.requester = requester
        self.level = level
        self.connectionName = connectionName
        self.database = database
        self.remaining = remaining
    }
}

/// What the user approved for a while (APR-9). It is only in memory, so it never outlives this app.
final class StandingApprovals: Sendable {
    /// Where an approval counts: one database of a connection as it is now, for one process. A change in any of them, also in what the connection lets
    /// agents do, needs another approval.
    struct Scope: Sendable, Hashable {
        let process: PeerAnchor.Process
        let connection: ConnectionConfig
        let access: AgentAccess
        let database: String?

        /// `nil` for what the user approves each time: a whole file, or a query with a price.
        init?(_ peer: PeerIdentity, on connection: ConnectionConfig, database: String?, _ operation: AgentOperation) {
            guard let anchor = peer.anchor, connection.agentAccess.canAsk, connection.canApproveForLonger else { return nil }
            switch operation {
            case .query, .schema: break
            case .dump, .restore: return nil
            }
            process = anchor.process
            self.connection = connection.relevantToAgents
            access = connection.agentAccess
            self.database = database
        }

        /// `nil` also when nobody has to approve it.
        init?(_ request: ApprovalRequest) {
            guard request.connection.agentAccess[request.assessment.action] == .ask else { return nil }
            self.init(request.peer, on: request.connection, database: request.database, request.operation)
        }
    }

    private struct Entry {
        let id = UUID()
        let scope: Scope
        let level: AgentAction
        let requester: PeerAnchor
        let deadline: ContinuousClock.Instant?

        /// Nothing is left of the other one: it covers less or the same, and does not last longer.
        func replaces(_ other: Entry) -> Bool {
            guard other.scope == scope, other.level <= level else { return false }
            guard other.level < level, let deadline else { return true }
            return other.deadline.map { $0 <= deadline } ?? false
        }
    }

    private struct State {
        /// The oldest first.
        var entries: [Entry] = []
        var turn = 0
    }

    private let state = Mutex(State())
    /// It goes on while the Mac sleeps, and changing the date does not move it.
    private let now: @Sendable () -> ContinuousClock.Instant
    private let isRunning: @Sendable (PeerAnchor.Process) -> Bool

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         isRunning: @escaping @Sendable (PeerAnchor.Process) -> Bool = { KernelProcessTable().origin(of: $0.pid)?.startedAt == $0.startedAt }) {
        self.now = now
        self.isRunning = isRunning
    }

    /// The highest action that is approved there now. The scope has the process that asks, so what was for one that ended does not count.
    func level(of scope: Scope) -> AgentAction? {
        let now = now()
        return state.withLock { $0.entries.filter { $0.scope == scope && $0.deadline.map { now < $0 } ?? true }.map(\.level).max() }
    }

    /// Changes when the user ends everything.
    var turn: Int { state.withLock { $0.turn } }

    /// Takes the place of the ones that it makes useless. Approving to delete for a while does not take away what is approved to read for longer.
    /// - Parameter turn: from before asking the user. If everything ended meanwhile, this one does too.
    func add(_ scope: Scope, upTo level: AgentAction, for requester: PeerAnchor, _ duration: ApprovalDuration, in turn: Int) {
        guard duration != .once else { return }
        removeEnded()
        let entry = Entry(scope: scope, level: level, requester: requester, deadline: duration.limit.map { now() + $0 })
        state.withLock { state in
            guard state.turn == turn else { return }
            state.entries.removeAll(where: entry.replaces)
            state.entries.append(entry)
        }
    }

    func end(_ id: UUID) { state.withLock { $0.entries.removeAll { $0.id == id } } }

    func endAll() {
        state.withLock { state in
            state.turn += 1
            state.entries = []
        }
    }

    /// The newest first.
    var all: [StandingApproval] {
        removeEnded()
        let now = now()
        return state.withLock { $0.entries }.reversed().map { entry in
            StandingApproval(id: entry.id, requester: entry.requester, level: entry.level, connectionName: entry.scope.connection.name, database: entry.scope.database,
                             remaining: entry.deadline.map { $0 - now })
        }
    }

    private func removeEnded() {
        let now = now()
        state.withLock { $0.entries.removeAll { !isRunning($0.requester.process) || $0.deadline.map { $0 <= now } ?? false } }
    }
}
