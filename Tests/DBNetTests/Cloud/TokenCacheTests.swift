import DBCore
@testable import DBNet
import Foundation
import Synchronization
import Testing

/// A clock that only moves when a test says so.
final class TestClock: Sendable {
    private let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { date.withLock { $0 } }
    func advance(by seconds: TimeInterval) { date.withLock { $0 += seconds } }
}

@Suite(.timeLimit(.minutes(1))) struct TokenCacheTests {
    private let clock = TestClock()
    private let count = Counter()

    private func cache() -> TokenCache<String, String> { TokenCache { [clock] in clock.now } }

    /// Waits until `gate` ends, and then gives a different token each time.
    private func make(_ gate: Gate = Gate(isOpen: true), lasts: TimeInterval = 600) -> @Sendable () async throws -> (token: String, goodUntil: Date) {
        { [clock, count] in
            let number = count.next()
            try await gate.wait()
            return ("token \(number)", clock.now.addingTimeInterval(lasts))
        }
    }

    final class Counter: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func next() -> Int { count.withLock { $0 += 1; return $0 } }
    }

    final class Gate: Sendable {
        private let isOpen: Mutex<Bool>
        init(isOpen: Bool = false) { self.isOpen = Mutex(isOpen) }
        func open() { isOpen.withLock { $0 = true } }
        func wait() async throws { while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) } }
    }

    private func waitUntil(_ condition: () -> Bool) async throws { while !condition() { try await Task.sleep(for: .milliseconds(5)) } }

    @Test func keepsATokenUntilItEnds() async throws {
        let cache = cache()
        #expect(try await cache.token(for: "a", make: make()) == "token 1")
        clock.advance(by: 599)
        #expect(try await cache.token(for: "a", make: make()) == "token 1")
        #expect(try await cache.token(for: "b", make: make()) == "token 2")
        clock.advance(by: 1)
        #expect(try await cache.token(for: "a", make: make()) == "token 3")
        cache.forget { $0 == "token 3" }
        #expect(try await cache.token(for: "a", make: make()) == "token 4")
        #expect(try await cache.token(for: "b", make: make()) == "token 2")
    }

    @Test func doesNotKeepWhatHasEnded() async throws {
        let cache = cache()
        for number in 1...2 { #expect(try await cache.token(for: "a", make: make(lasts: 0)) == "token \(number)") }
    }

    @Test func asksOnceForAllThatWait() async throws {
        let cache = cache(), gate = Gate()
        let tasks = (0..<20).map { _ in Task { try await cache.token(for: "a", make: make(gate)) } }
        try await waitUntil { count.value == 1 }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        for task in tasks { #expect(try await task.value == "token 1") }
    }

    @Test func oneThatLeavesDoesNotDisturbTheOthers() async throws {
        let cache = cache(), gate = Gate()
        let first = Task { try await cache.token(for: "a", make: make(gate)) }
        try await waitUntil { count.value == 1 }
        let second = Task { try await cache.token(for: "a", make: make(gate)) }
        try await Task.sleep(for: .milliseconds(50))
        first.cancel()
        await #expect(throws: DBError.cancelled) { try await first.value }
        gate.open()
        #expect(try await second.value == "token 1")
    }

    @Test func stopsWhenNobodyWaits() async throws {
        let cache = cache(), wasCancelled = Mutex(false)
        let task = Task {
            try await cache.token(for: "a") {
                do { try await Task.sleep(for: .seconds(60)) } catch { wasCancelled.withLock { $0 = true }; throw error }
                return ("late", .distantFuture)
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: DBError.cancelled) { try await task.value }
        try await waitUntil { wasCancelled.withLock { $0 } }
        #expect(try await cache.token(for: "a", make: make()) == "token 1")
    }

    @Test func errorsAreForAllAndAreNotKept() async throws {
        let cache = cache(), gate = Gate(), problem = DBError.authentication("no")
        let tasks = (0..<3).map { _ in Task { try await cache.token(for: "a") { try await gate.wait(); throw problem } } }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        for task in tasks { await #expect(throws: problem) { try await task.value } }
        #expect(try await cache.token(for: "a", make: make()) == "token 1")
    }
}
