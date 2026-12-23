import Dispatch
import Synchronization

/// Runs calls that wait for a disk away from the threads of Swift concurrency, which are few: the file may be in a server that does not
/// answer. `body` can ask if the task was cancelled.
func blockingWork<Value: Sendable>(_ body: @escaping @Sendable (_ isCancelled: () -> Bool) throws -> Value) async throws -> Value {
    let flag = CancellationFlag()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try body { flag.isSet } }) }
        }
    } onCancel: { flag.set() }
}

private final class CancellationFlag: Sendable {
    private let state = Atomic(false)
    var isSet: Bool { state.load(ordering: .relaxed) }
    func set() { state.store(true, ordering: .relaxed) }
}
