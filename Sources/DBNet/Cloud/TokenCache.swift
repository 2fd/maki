import DBCore
import Foundation
import Synchronization

/// Keeps tokens in memory until shortly before they expire, and asks once for the one that several tasks need at the same time.
final class TokenCache<Key: Hashable & Sendable, Token: Sendable>: Sendable {
    typealias Fresh = (token: Token, goodUntil: Date)

    private struct Request {
        let number: Int
        let task: Task<Void, Never>
        var waiters: [Int: OneShot<Token>] = [:]
    }

    private struct State {
        var tokens: [Key: Fresh] = [:]
        var requests: [Key: Request] = [:]
        var lastNumber = 0
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date) { self.now = now }

    /// Cancelling one of several tasks that wait does not disturb the others. `make` is cancelled when nobody waits anymore, and its errors
    /// are not kept.
    func token(for key: Key, make: @escaping @Sendable () async throws -> Fresh) async throws -> Token {
        let waiter = OneShot<Token>()
        let number = state.withLock { state -> Int in
            let time = now()
            state.tokens = state.tokens.filter { $0.value.goodUntil > time }
            state.lastNumber += 1
            let number = state.lastNumber
            if let token = state.tokens[key]?.token {
                waiter.resolve(.success(token))
            } else {
                // The task cannot finish before it is stored, because it needs this lock.
                state.requests[key, default: Request(number: number, task: Task { await self.run(key, number, make) })].waiters[number] = waiter
            }
            return number
        }
        do {
            return try await waiter.value()
        } catch {
            leave(key, number)
            throw error
        }
    }

    /// For a token that the server did not accept.
    func forget(where isBad: (Token) -> Bool) { state.withLock { state in state.tokens = state.tokens.filter { !isBad($0.value.token) } } }

    private func run(_ key: Key, _ number: Int, _ make: @Sendable () async throws -> Fresh) async {
        let result: Result<Fresh, DBError>
        do { result = .success(try await make()) } catch { result = .failure(error as? DBError ?? .cancelled) }
        let waiters = state.withLock { state -> [OneShot<Token>] in
            guard let request = state.requests[key], request.number == number else { return [] }
            state.requests[key] = nil
            if case .success(let fresh) = result, fresh.goodUntil > now() { state.tokens[key] = fresh }
            return Array(request.waiters.values)
        }
        for waiter in waiters { waiter.resolve(result.map(\.token)) }
    }

    private func leave(_ key: Key, _ number: Int) {
        let abandoned = state.withLock { state -> Task<Void, Never>? in
            guard state.requests[key]?.waiters.removeValue(forKey: number) != nil, let request = state.requests[key], request.waiters.isEmpty else { return nil }
            state.requests[key] = nil
            return request.task
        }
        abandoned?.cancel()
    }
}
