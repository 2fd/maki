import DBCore
import DBNet
import Synchronization

/// Lets one operation through at a time, in order of arrival. An actor alone would interleave them at every suspension.
final class Turnstile: Sendable {
    private struct State {
        var isTaken = false
        var lastID = 0
        var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    }
    private let state = Mutex(State())

    /// Every return without an error needs a call to `leave`.
    nonisolated(nonsending) func enter() async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, DBError>? in
                    // The cancellation handler may have run already; from here on it waits for this lock.
                    if Task.isCancelled { return .failure(.cancelled) }
                    if state.isTaken {
                        state.waiting.append((id, continuation))
                        return nil
                    }
                    state.isTaken = true
                    return .success(())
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
            state.isTaken = !state.waiting.isEmpty
            return state.isTaken ? state.waiting.removeFirst() : nil
        }
        next?.continuation.resume()
    }

    /// Turns away everyone that has not started.
    func dismissWaiting(_ error: DBError) {
        let waiting = state.withLock { state in
            defer { state.waiting = [] }
            return state.waiting
        }
        for waiter in waiting { waiter.continuation.resume(throwing: error) }
    }
}

/// Closes a stream when the time runs out, which wakes up whoever reads it.
final class Watchdog: Sendable {
    private final class Flag: Sendable { let isRaised = Atomic(false) }
    private let flag = Flag()
    private let task: Task<Void, Never>

    init(_ limit: Duration, closing stream: ByteStream) {
        task = Task { [flag] in
            do { try await Task.sleep(for: limit) } catch { return }
            flag.isRaised.store(true, ordering: .releasing)
            stream.close()
        }
    }

    deinit { task.cancel() }

    var hasFired: Bool { flag.isRaised.load(ordering: .acquiring) }
}
