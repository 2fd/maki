import CSQLiteShim
import DBCore
import Foundation
import SQLite3
import Synchronization

/// Stops what a connection does, from any thread. SQLite asks it now and then whether to go on, also while it waits for a file in use.
final class Interruption: Sendable {
    enum Reason: Sendable { case cancelled, timeout }

    private struct State {
        /// The ones that are open. SQLite must not hear about the others any more.
        var handles: [Handle] = []
        var call: UInt64?
        var reason: Reason?
        /// When somebody cancelled it.
        var cancelled: ContinuousClock.Instant?
        var deadline: ContinuousClock.Instant?
        /// Of the wait for another app that uses the file.
        var waitingSince: ContinuousClock.Instant?
        var patience = Duration.seconds(5)
        var observer: (@Sendable () -> Void)?
        var observed: ContinuousClock.Instant?
    }
    private struct Handle: @unchecked Sendable, Hashable { let pointer: OpaquePointer }

    private let state = Mutex(State())
    private let lastCall = Atomic<UInt64>(0)

    /// Bytecode instructions between two questions: far less than a millisecond.
    private static let interval: Int32 = 2_000

    // MARK: Connection

    /// A connection must call `detach` before it closes. There can be several, for a copy.
    /// - Returns: `false` if SQLite does not take the functions that ask, instead of its own.
    func attach(to handle: OpaquePointer) -> Bool {
        state.withLock { $0.handles.append(Handle(pointer: handle)) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        sqlite3_progress_handler(handle, Self.interval, { context in
            guard let context else { return 1 }
            return Unmanaged<Interruption>.fromOpaque(context).takeUnretainedValue().mustStop() ? 1 : 0
        }, context)
        sqlite3_busy_handler(handle, { context, attempts in
            guard let context else { return 0 }
            return Unmanaged<Interruption>.fromOpaque(context).takeUnretainedValue().waitForFile(attempts) ? 1 : 0
        }, context)
        return csqlite_replace_functions(handle, { context in
            guard let context else { return 1 }
            return Unmanaged<Interruption>.fromOpaque(context).takeUnretainedValue().mustStop() ? 1 : 0
        }, context) == SQLITE_OK
    }

    func detach(from handle: OpaquePointer) { state.withLock { $0.handles.removeAll { $0.pointer == handle } } }

    /// How long it waits for a file that somebody else is using.
    var patience: Duration {
        get { state.withLock { $0.patience } }
        set { state.withLock { $0.patience = newValue } }
    }

    // MARK: Calls

    func makeCall() -> UInt64 { lastCall.add(1, ordering: .relaxed).newValue }

    func begin(_ call: UInt64) {
        state.withLock { state in (state.call, state.reason, state.cancelled, state.deadline, state.waitingSince) = (call, nil, nil, nil, nil) }
    }

    func end() { state.withLock { state in (state.call, state.reason, state.cancelled, state.deadline) = (nil, nil, nil, nil) } }

    /// From now on, for the statement that starts.
    func limit(to timeout: Duration?) {
        // Clocks overflow with the largest durations.
        state.withLock { $0.deadline = timeout.map { .now + min($0, .seconds(31_536_000)) } }
    }

    /// - Parameter call: `nil` for whichever is in progress. One that did not start yet, or that ended, is not affected.
    func cancel(_ call: UInt64? = nil) {
        state.withLock { state in
            guard let current = state.call, call == nil || call == current else { return }
            state.reason = .cancelled
            state.cancelled = state.cancelled ?? .now
            // It also gets out of the few things that never ask. The lock is what keeps the connections open meanwhile.
            for handle in state.handles { sqlite3_interrupt(handle.pointer) }
        }
    }

    /// Why the current call has to end, if it has to.
    var reason: Reason? {
        state.withLock { state in
            if state.reason == nil, let deadline = state.deadline, deadline <= .now { state.reason = .timeout }
            return state.reason
        }
    }

    /// How long ago the current call had to end. `nil` if it can go on, or if there is none.
    var delay: Duration? {
        state.withLock { state in
            guard state.call != nil, let end = [state.cancelled, state.deadline].compactMap(\.self).min() else { return nil }
            let delay = ContinuousClock.now - end
            return delay < .zero ? nil : delay
        }
    }

    // MARK: In the thread of the connection, called by SQLite

    /// Something to do now and then while a long statement runs, such as telling how it goes. It must not use the connection.
    func observe(_ observer: (@Sendable () -> Void)?) { state.withLock { ($0.observer, $0.observed) = (observer, nil) } }

    private func mustStop() -> Bool {
        let observer = state.withLock { state -> (@Sendable () -> Void)? in
            guard let observer = state.observer, state.observed.map({ .now - $0 > .milliseconds(200) }) ?? true else { return nil }
            state.observed = .now
            return observer
        }
        observer?()
        return reason != nil
    }

    /// - Returns: Whether to try again.
    private func waitForFile(_ attempts: Int32) -> Bool {
        let isOver = state.withLock { state in
            let start = attempts == 0 ? .now : state.waitingSince ?? .now
            state.waitingSince = start
            return ContinuousClock.now - start >= state.patience
        }
        guard !isOver, reason == nil else { return false }
        Thread.sleep(forTimeInterval: min(0.001 * Double(1 << min(attempts, 5)), 0.025))
        return true
    }
}
