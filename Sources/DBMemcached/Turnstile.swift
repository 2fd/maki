import DBCore
import Synchronization

/// Lets one operation through at a time, in order of arrival: an actor alone would interleave them at every `await`.
final class Turnstile: Sendable {
    private struct State {
        var isOccupied = false
        var lastID = 0
        var waiters: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    }
    private let state = Mutex(State())

    /// Every return without an error needs one `leave()`.
    func enter() async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, DBError>? in
                    // The cancellation handler may have run already; from here on it waits for this lock.
                    guard !Task.isCancelled else { return .failure(.cancelled) }
                    guard state.isOccupied else {
                        state.isOccupied = true
                        return .success(())
                    }
                    state.waiters.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: DBError.cancelled)
        }
    }

    func leave() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.waiters.isEmpty else {
                state.isOccupied = false
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
