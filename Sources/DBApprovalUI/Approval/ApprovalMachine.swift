import DBAgent
import DBCore
import Foundation

/// The answer to one request. It is given once, and it only approves what `digest` stands for (APR-6, APR-8).
struct ApprovalMachine: Sendable {
    enum Event: Sendable {
        case authenticated
        /// With the button, when the settings let it approve.
        case allowedByUser
        case authenticationUnavailable
        case deniedByUser
        /// The requester left, or the broker took the question back.
        case withdrawn
        case timePassed
    }

    let digest: Data
    let expiresAt: Date
    /// What the user has chosen until now (APR-9, APR-10). The answer approves it.
    private(set) var duration: ApprovalDuration
    private(set) var level: AgentAction
    private let needed: AgentAction
    private let durations: [ApprovalDuration], levels: [AgentAction]
    private(set) var decision: ApprovalDecision?

    /// - Parameter standardDuration: for the connections that do not say it.
    init(_ request: ApprovalRequest, standardDuration: ApprovalDuration = .once) {
        digest = request.digest
        expiresAt = request.expiresAt
        (durations, levels, needed) = (request.durations, request.levels, request.assessment.action)
        let suggested = request.connection.suggestedDuration(standard: standardDuration)
        duration = durations.contains(suggested) ? suggested : .once
        level = needed
    }

    /// Once is only for the request, so the level goes back to what it needs.
    mutating func choose(_ duration: ApprovalDuration) {
        guard durations.contains(duration) else { return }
        self.duration = duration
        if duration == .once { level = needed }
    }

    /// More than the request needs is for the ones that come later, so it takes the shortest time if there was none.
    mutating func choose(_ level: AgentAction) {
        guard levels.contains(level) else { return }
        self.level = level
        if level != needed, duration == .once { duration = durations.first { $0 != .once } ?? .once }
    }

    mutating func handle(_ event: Event, at now: Date) {
        guard decision == nil else { return }
        let hasExpired = now >= expiresAt
        switch event {
        // An answer that comes too late does not count.
        case .authenticated, .allowedByUser: decision = hasExpired ? .denied(.expired) : .approved(digest: digest, duration: duration, upTo: level == needed ? nil : level)
        case .authenticationUnavailable: decision = .denied(.authenticationUnavailable)
        case .deniedByUser: decision = .denied(.deniedByUser)
        case .withdrawn: decision = .denied(.requesterDisconnected)
        case .timePassed: if hasExpired { decision = .denied(.expired) }
        }
    }

    /// Rounded up, so that zero means that it expired.
    func secondsLeft(at now: Date) -> Int {
        let seconds = expiresAt.timeIntervalSince(now).rounded(.up)
        return seconds > 0 ? Int(min(seconds, 86_400)) : 0
    }
}
