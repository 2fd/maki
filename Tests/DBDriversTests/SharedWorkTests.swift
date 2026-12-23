import DBCore
import Synchronization
import Testing
@testable import DBDrivers

@Suite(.timeLimit(.minutes(1))) struct SharedWorkTests {
    /// Waits until it is cancelled or `finish` runs.
    private final class Job: Sendable {
        private let stream = AsyncStream.makeStream(of: Void.self)
        let wasCancelled = Mutex(false)

        func run() async throws -> Int {
            for await _ in stream.stream { return 42 }
            wasCancelled.withLock { $0 = true }
            throw DBError.cancelled
        }
        func finish() { stream.continuation.yield() }
    }

    @Test func everyCallerGetsTheResult() async throws {
        let job = Job(), work = SharedWork { try await job.run() }
        async let first = work.value()
        async let second = work.value()
        job.finish()
        #expect(try await [first, second] == [42, 42])
        #expect(try await work.value() == 42)
        #expect(work.canBeJoined)
    }

    @Test func theLastCallerToLeaveStopsTheWork() async throws {
        let job = Job(), work = SharedWork { try await job.run() }
        let callers = (0..<3).map { _ in Task { try await work.value() } }
        try await Task.sleep(for: .milliseconds(50))
        for caller in callers.dropLast() {
            caller.cancel()
            #expect(try await failure { try await caller.value } == .cancelled)
        }
        #expect(work.canBeJoined)
        #expect(!job.wasCancelled.withLock { $0 })
        callers[2].cancel()
        #expect(try await failure { try await callers[2].value } == .cancelled)
        #expect(!work.canBeJoined)
        try await waitUntil { job.wasCancelled.withLock { $0 } }
        // Whoever comes later has to start it again.
        #expect(try await work.value() == nil)
    }

    @Test func aFailureReachesEverybody() async throws {
        let work = SharedWork { () -> Int in throw DBError.timeout("Late.") }
        #expect(try await failure { try await work.value() } == .timeout("Late."))
        #expect(!work.canBeJoined)
    }

    @Test func cancellingReleasesEverybody() async throws {
        let job = Job(), work = SharedWork { try await job.run() }
        let caller = Task { try await work.value() }
        try await Task.sleep(for: .milliseconds(20))
        work.cancel()
        #expect(try await failure { try await caller.value } == .cancelled)
        try await waitUntil { job.wasCancelled.withLock { $0 } }
    }

    @Test func noCallerIsForgottenWhenEverythingHappensAtOnce() async throws {
        for round in 0..<300 {
            let job = Job(), work = SharedWork { try await job.run() }
            let callers = (0..<4).map { _ in Task { try await work.value() } }
            let finishing = Task { job.finish() }
            for caller in callers.prefix(round % 5) { caller.cancel() }
            await finishing.value
            for (index, caller) in callers.enumerated() {
                switch await caller.result {
                case .success(let value): #expect(value == 42 || value == nil)
                case .failure(let error): #expect(index < round % 5 && error as? DBError == .cancelled)
                }
            }
        }
    }
}
