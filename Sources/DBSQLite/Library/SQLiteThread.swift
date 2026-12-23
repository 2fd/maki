import Foundation
import Synchronization

/// The thread of one connection. SQLite blocks while it works, so it cannot use the threads that the whole app shares, and it goes as deep in
/// its stack as the views and the expressions of a file ask: a thousand nested views do not fit in the 512 KB of a dispatch queue, and the app
/// would crash.
final class SQLiteThread: SerialExecutor {
    /// Only what is used takes memory.
    private static let stackSize = 64 << 20

    private final class Jobs: Sendable {
        private struct State {
            var waiting: [UnownedJob] = []
            var isStopped = false
        }
        private let state = Mutex(State())
        private let signal = DispatchSemaphore(value: 0)

        func add(_ job: UnownedJob) {
            state.withLock { $0.waiting.append(job) }
            signal.signal()
        }

        func stop() {
            state.withLock { $0.isStopped = true }
            signal.signal()
        }

        /// Waits for the next one. `nil` once it stopped and nothing is left.
        func next() -> UnownedJob? {
            signal.wait()
            return state.withLock { $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }
        }
    }

    private let jobs = Jobs()

    init() {
        let thread = Thread { [jobs, weak self] in
            // A job belongs to an actor that keeps its executor, so there is one while there are jobs.
            while let job = jobs.next(), let executor = self { job.runSynchronously(on: executor.asUnownedSerialExecutor()) }
        }
        thread.stackSize = Self.stackSize
        thread.name = "SQLite"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    deinit { jobs.stop() }

    func enqueue(_ job: consuming ExecutorJob) { jobs.add(UnownedJob(job)) }
}
