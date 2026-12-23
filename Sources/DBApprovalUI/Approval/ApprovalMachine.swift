import DBAgent
import Foundation

/// The answer to one request. It is given once, and it only approves what `digest` stands for (APR-6, APR-8).
struct ApprovalMachine: Sendable {
    enum Event: Sendable {
        case authenticated
        case authenticationUnavailable
        case deniedByUser
        /// The requester left, or the broker took the question back.
        case withdrawn
        case timePassed
    }

    let digest: Data
    let expiresAt: Date
    private(set) var decision: ApprovalDecision?

    init(_ request: ApprovalRequest) {
        digest = request.digest
        expiresAt = request.expiresAt
    }

    mutating func handle(_ event: Event, at now: Date) {
        guard decision == nil else { return }
        let hasExpired = now >= expiresAt
        switch event {
        // A finger that comes too late does not count.
        case .authenticated: decision = hasExpired ? .denied(.expired) : .approved(digest: digest)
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
