import DBCore
import Foundation
import Synchronization

/// Nobody waits for ever for the thread of a session. SQLite asks whether to go on between two of its instructions, and one can take minutes: a `LIKE` with a
/// long text, or `snippet` with many matches. Nothing can stop a thread from outside, so whoever waits for it leaves, and it ends by itself.
extension SQLiteSession {
    /// Runs `body`, which uses the thread of the session. It ends when `body` does, or a moment after SQLite had to stop and did not.
    ///
    /// Not for what writes in a file of the caller, who closes it afterwards.
    nonisolated func leavingWhenStuck<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard !isLost else { throw Self.lost }
        let turn = Turn(), work = Task { try await Turn.$current.withValue(turn) { try await body() } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let answer = Answer(continuation)
                let watch = Task {
                    while (try? await Task.sleep(for: min(tuning.grace / 4, .milliseconds(250)))) != nil {
                        guard let error = loseIfStuck(turn) else { continue }
                        return answer.give(.failure(error))
                    }
                }
                Task {
                    answer.give(await work.result)
                    watch.cancel()
                }
            }
        } onCancel: { work.cancel() }
    }

    static let lost = DBError.connection("SQLite was told to stop a statement of this session and is still working on it, so the session cannot be used any more.")

    /// Whether what somebody waits for got to the thread.
    final class Turn: Sendable {
        @TaskLocal static var current: Turn?
        private let started = Atomic(false)
        var isStarted: Bool { started.load(ordering: .acquiring) }
        func start() { started.store(true, ordering: .releasing) }
    }

    /// - Returns: What to say to the one who waits, if the session is lost.
    private nonisolated func loseIfStuck(_ turn: Turn) -> DBError? {
        if !isLost {
            guard let delay = interruption.delay, delay > tuning.grace else { return nil }
            isLost = true
            // As soon as the thread is free again, so that the file has no locks.
            Task { await release() }
        }
        // It never will.
        guard turn.isStarted else { return Self.lost }
        guard isReadOnly else {
            return .outcomeUnknown("The statement was told to stop, and SQLite did not do it in time. It is not known if it will change something. The session was closed.")
        }
        return interruption.reason == .timeout ? .timeout("The statement took too long and SQLite did not stop it in time, so the session was closed.") : .cancelled
    }
}

/// The first answer of two is the one that counts.
private final class Answer<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, any Error>?>

    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = Mutex(continuation) }

    func give(_ result: Result<Value, any Error>) {
        continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }?.resume(with: result)
    }
}
