import DBAgent
import DBApprovalUI
import DBCore
import Foundation
import Observation

/// Knows what the user approved for agents, or lets them run without asking, and has not ended: quitting asks about it (SEC-3), and the user can stop a dump or a restore
/// (DMP-11).
@MainActor @Observable
final class ApprovedRequests: ApprovalAuthority, AuditSink {
    enum Work: Hashable {
        case statement, dump
        /// The service decides what stays in the database if it stops.
        case restore(ServiceKind)
    }

    private struct Request {
        let work: Work
        var isStopping = false
    }

    @ObservationIgnored private let authority: any ApprovalAuthority
    @ObservationIgnored private let log: any AuditSink
    /// The one that asks this for approval, so it comes later. `AppServices` keeps it.
    @ObservationIgnored private weak var broker: AgentBroker?
    /// The broker may stop waiting for an answer, and then one that comes later runs nothing.
    @ObservationIgnored private var asking: Set<UUID> = []
    private var approved: [UUID: Request] = [:] { didSet { keepAwake(!approved.isEmpty) } }
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    init(authority: any ApprovalAuthority, log: any AuditSink) {
        self.authority = authority
        self.log = log
    }

    func connect(to broker: AgentBroker) { self.broker = broker }

    /// What was approved and did not end.
    var running: [Work] { approved.values.map(\.work) }

    func requestApproval(for request: ApprovalRequest) async -> ApprovalDecision {
        asking.insert(request.id)
        let decision = await authority.requestApproval(for: request)
        if asking.remove(request.id) != nil, case .approved = decision { approved[request.id] = Request(work: Work(request)) }
        return decision
    }

    func willRunWithoutAsking(_ request: ApprovalRequest) async {
        approved[request.id] = Request(work: Work(request))
        await authority.willRunWithoutAsking(request)
    }

    func record(_ record: AuditRecord) async {
        if record.outcome != .running {
            asking.remove(record.id)
            approved[record.id] = nil
        }
        await log.record(record)
    }

    /// A dump can take hours. Meanwhile macOS would slow down an app without windows, and a Mac that sleeps loses the connection.
    private func keepAwake(_ isNeeded: Bool) {
        guard isNeeded != (activity != nil) else { return }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = isNeeded ? ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Running what an agent asked for") : nil
    }
}

extension ApprovedRequests: RunningRequests {
    func stopState(of request: UUID) -> StopState? {
        // A statement has a time limit.
        guard let request = approved[request], request.work != .statement else { return nil }
        return request.isStopping ? .stopping : .available
    }

    func stop(_ request: UUID) {
        guard stopState(of: request) == .available else { return }
        approved[request]?.isStopping = true
        broker?.cancel(request)
    }
}

private extension ApprovedRequests.Work {
    init(_ request: ApprovalRequest) {
        self = switch request.operation {
        case .query, .schema: .statement
        case .dump: .dump
        case .restore: .restore(request.connection.serviceKind)
        }
    }
}
