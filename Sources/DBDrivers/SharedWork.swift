import DBCore
import Synchronization

/// Work that several callers wait for. A cancelled caller leaves at once, and the work is cancelled when the last one leaves.
final class SharedWork<Value: Sendable>: Sendable {
    private enum Phase {
        case running
        case finished(Result<Value, any Error>)
        /// Everybody left. Whatever it still produces is dropped.
        case abandoned
    }

    private struct State {
        var phase = Phase.running
        var task: Task<Void, Never>?
        var callers: [Int: CheckedContinuation<Value?, any Error>] = [:]
        var lastID = 0

        /// The task to cancel, if there is nobody left.
        mutating func abandonIfEmpty() -> Task<Void, Never>? {
            guard case .running = phase, callers.isEmpty else { return nil }
            phase = .abandoned
            return task
        }
    }
    private let state = Mutex(State())

    init(_ work: @escaping @Sendable () async throws -> Value) {
        let task = Task {
            let result: Result<Value, any Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            finish(result)
        }
        state.withLock { $0.task = task }
    }

    /// False once it failed or everybody left: it has to start again.
    var canBeJoined: Bool {
        state.withLock { state in
            switch state.phase {
            case .running, .finished(.success): true
            case .finished(.failure), .abandoned: false
            }
        }
    }

    /// `nil` when everybody else had left before this caller arrived: start the work again.
    func value() async throws -> Value? {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (answer, task) = state.withLock { state -> (Result<Value?, any Error>?, Task<Void, Never>?) in
                    switch state.phase {
                    case .finished(let result): return (result.map { $0 }, nil)
                    case .abandoned: return (.success(nil), nil)
                    case .running:
                        // The cancellation handler may have run already; from here on it waits for this lock.
                        if Task.isCancelled { return (.failure(DBError.cancelled), state.abandonIfEmpty()) }
                        state.callers[id] = continuation
                        return (nil, nil)
                    }
                }
                task?.cancel()
                if let answer { continuation.resume(with: answer) }
            }
        } onCancel: {
            leave(id)
        }
    }

    /// Everybody who waits gets `DBError.cancelled`.
    func cancel() {
        let task = state.withLock { $0.task }
        finish(.failure(DBError.cancelled))
        task?.cancel()
    }

    private func leave(_ id: Int) {
        let (caller, task) = state.withLock { state in
            let caller = state.callers.removeValue(forKey: id)
            return (caller, caller == nil ? nil : state.abandonIfEmpty())
        }
        task?.cancel()
        caller?.resume(throwing: DBError.cancelled)
    }

    private func finish(_ result: Result<Value, any Error>) {
        let callers = state.withLock { state -> [CheckedContinuation<Value?, any Error>] in
            guard case .running = state.phase else { return [] }
            state.phase = .finished(result)
            defer { state.callers = [:] }
            return Array(state.callers.values)
        }
        for caller in callers { caller.resume(with: result.map { $0 }) }
    }
}
