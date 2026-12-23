import DBCore
import Synchronization

/// Runs `operation` and cancels it once `duration` passes, throwing `DBError.timeout`. `nil` means no limit.
/// The operation must react to task cancellation, as everything in this module does; `message` is built when time runs out.
public func withTimeout<Value: Sendable>(
    _ duration: Duration?, _ message: @autoclosure @escaping @Sendable () -> String,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    guard let duration else { return try await operation() }
    return try await withThrowingTaskGroup(of: Value.self) { group in
        defer { group.cancelAll() }
        group.addTask { try await operation() }
        group.addTask {
            do { try await Task.sleep(for: duration) } catch { throw DBError.cancelled }
            throw DBError.timeout(message())
        }
        guard let value = try await group.next() else { throw DBError.cancelled }
        return value
    }
}

/// Bridges one callback to one waiter. The first result wins; cancelling the waiter counts as a result.
final class OneShot<Value: Sendable>: Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<Value, any Error>)
        case resolved(Result<Value, DBError>)
    }
    private let state = Mutex(State.idle)

    func resolve(_ result: Result<Value, DBError>) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            switch state {
            case .idle:
                state = .resolved(result)
                return nil
            case .waiting(let continuation):
                state = .resolved(result)
                return continuation
            case .resolved:
                return nil
            }
        }
        continuation?.resume(with: result)
    }

    /// Call once.
    nonisolated(nonsending) func value() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = state.withLock { state -> Result<Value, DBError>? in
                    if case .resolved(let result) = state { return result }
                    state = .waiting(continuation)
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            resolve(.failure(.cancelled))
        }
    }
}
