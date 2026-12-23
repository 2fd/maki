import DBCore
import Synchronization

/// Runs the calls of a session one after another: an actor lets others in at every `await`. The one that runs can be stopped from outside.
final class CallLine: Sendable {
    private struct State {
        var isBusy = false
        var lastID = 0
        var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
        var stop: (@Sendable () -> Void)?
        /// Somebody asked to stop a call that was about to start.
        var isStopped = false
    }
    private let state = Mutex(State())

    /// Stops the call that runs now, as if its task was cancelled.
    func cancel() {
        let stop = state.withLock { state in
            state.isStopped = state.isBusy
            return state.stop
        }
        stop?()
    }

    func run<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await enter()
        defer { leave() }
        let work = Task { try await body() }
        let isStopped = state.withLock { state in
            state.stop = { work.cancel() }
            return state.isStopped
        }
        if isStopped { work.cancel() }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private func enter() async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, any Error>? in
                    // The handler of the cancellation may have run already. From here on it waits for this lock.
                    if Task.isCancelled { return .failure(DBError.cancelled) }
                    guard state.isBusy else { state.isBusy = true; return .success(()) }
                    state.waiting.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { state in state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0) } }
            waiter?.continuation.resume(throwing: DBError.cancelled)
        }
    }

    private func leave() {
        let next = state.withLock { state in
            (state.stop, state.isStopped) = (nil, false)
            guard !state.waiting.isEmpty else { state.isBusy = false; return nil as CheckedContinuation<Void, any Error>? }
            return state.waiting.removeFirst().continuation
        }
        next?.resume()
    }
}
