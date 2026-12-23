import DBCore
import Synchronization

/// Runs calls one at a time and in order: an actor lets other calls in at every `await`.
final class CallQueue: Sendable {
    private struct State {
        var isBusy = false
        var lastID = 0
        var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    }
    private let state = Mutex(State())

    var isBusy: Bool { state.withLock { $0.isBusy } }

    /// Every call that returns needs one `leave`. Throws `cancelled` when the task is cancelled before its turn.
    nonisolated(nonsending) func enter() async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, any Error>? in
                    // The cancellation handler may have run already; from here on it waits for this lock.
                    if Task.isCancelled { return .failure(DBError.cancelled) }
                    guard state.isBusy else { state.isBusy = true; return .success(()) }
                    state.waiting.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: DBError.cancelled)
        }
    }

    func leave() {
        let next = state.withLock { state in
            guard !state.waiting.isEmpty else { state.isBusy = false; return nil as CheckedContinuation<Void, any Error>? }
            return state.waiting.removeFirst().continuation
        }
        next?.resume()
    }
}

