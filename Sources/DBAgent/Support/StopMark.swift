import Synchronization

/// Says that the user stopped a request. The task of a request is also cancelled when the requester leaves, and only this tells one from
/// the other. It has to be set before the task is cancelled.
final class StopMark: Sendable {
    private let state = Mutex(false)
    var isSet: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}
