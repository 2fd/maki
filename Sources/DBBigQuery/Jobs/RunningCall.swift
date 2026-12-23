import DBCore
import Foundation
import Synchronization

/// One call to the session, and how to stop it.
///
/// What is free can just be abandoned. A job cannot: it goes on in BigQuery, and costs, until somebody cancels it there. So from the moment
/// that a job is asked for, stopping means to cancel the job and to wait for what BigQuery says about it.
final class RunningCall: Sendable {
    enum Reason: Sendable, Hashable { case cancelled, timeout }

    private enum Phase {
        case free
        /// `nil` until BigQuery says which one it is.
        case job(JobReference?)
    }

    private struct State {
        var phase = Phase.free
        var reason: Reason?
        var stopTime: ContinuousClock.Instant?
        var abandon: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let cancelJob: @Sendable (JobReference) -> Void

    /// - Parameter cancelJob: Returns at once.
    init(cancelJob: @escaping @Sendable (JobReference) -> Void) { self.cancelJob = cancelJob }

    var reason: Reason? { state.withLock { $0.reason } }
    /// When it was asked to stop.
    var stopTime: ContinuousClock.Instant? { state.withLock { $0.stopTime } }

    /// - Parameter abandon: Cancels the task of the call.
    func start(abandon: @escaping @Sendable () -> Void) {
        let isStopped = state.withLock { state in
            state.abandon = abandon
            return state.reason != nil
        }
        if isStopped { abandon() }
    }

    func stop(_ reason: Reason) {
        let (abandon, job) = state.withLock { state -> ((@Sendable () -> Void)?, JobReference?) in
            guard state.reason == nil else { return (nil, nil) }
            (state.reason, state.stopTime) = (reason, .now)
            switch state.phase {
            case .free: return (state.abandon, nil)
            case .job(let job): return (nil, job)
            }
        }
        abandon?()
        if let job { cancelJob(job) }
    }

    /// Call it before asking for a job. Throws if there must not be one.
    func beginJob(_ job: JobReference? = nil) throws(DBError) {
        let isStopped = state.withLock { state in
            if state.reason == nil { state.phase = .job(job) }
            return state.reason != nil
        }
        if isStopped { throw .cancelled }
    }

    func jobStarted(_ job: JobReference) {
        let isStopped = state.withLock { state in
            state.phase = .job(job)
            return state.reason != nil
        }
        if isStopped { cancelJob(job) }
    }

    /// What is left is free.
    func endJob() throws(DBError) {
        let isStopped = state.withLock { state in
            state.phase = .free
            return state.reason != nil
        }
        if isStopped { throw .cancelled }
    }
}
