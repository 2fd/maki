import DBCore
import Synchronization

/// Runs the calls of a session one at a time and in order, and cancels them from outside.
///
/// An actor alone is not enough: while a call waits for the server, the actor accepts the next one.
final class CallQueue: Sendable {
    private struct State {
        var isBusy = false
        var lastID = 0
        var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
        var cancellations: [Int: @Sendable () -> Void] = [:]
    }
    private let state = Mutex(State())

    /// Cancelling the caller cancels `operation`, which must react to it.
    func run<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let id = nextID()
        let task = Task {
            try await enter(id)
            defer { leave() }
            return try await operation()
        }
        state.withLock { $0.cancellations[id] = { task.cancel() } }
        defer { state.withLock { $0.cancellations[id] = nil } }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Cancels the running call and the ones that wait for it.
    func cancelAll() {
        for cancel in state.withLock({ Array($0.cancellations.values) }) { cancel() }
    }

    private func nextID() -> Int {
        state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
    }

    private func enter(_ id: Int) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result = state.withLock { state -> Result<Void, any Error>? in
                    // The cancellation handler may have run already; from here on it waits for this lock.
                    if Task.isCancelled { return .failure(DBError.cancelled) }
                    if state.isBusy {
                        state.waiting.append((id, continuation))
                        return nil
                    }
                    state.isBusy = true
                    return .success(())
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let continuation = state.withLock { state in
                state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0).continuation }
            }
            continuation?.resume(throwing: DBError.cancelled)
        }
    }

    private func leave() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.waiting.isEmpty else {
                state.isBusy = false
                return nil
            }
            return state.waiting.removeFirst().continuation
        }
        next?.resume()
    }
}
