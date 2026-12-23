import DBCore
import Foundation
import Synchronization

/// Knows the sessions of the whole app, those of the windows and those of the agents, so that quitting can wait for the servers.
final class SessionRegistry: SessionProviding {
    private struct State {
        var closers: [UUID: @Sendable () async -> Void] = [:]
        var isClosed = false
    }

    private let provider: any SessionProviding
    private let patience: Duration
    private let state = Mutex(State())

    /// - Parameter patience: for a server to say that it stopped.
    init(_ provider: any SessionProviding, patience: Duration) {
        self.provider = provider
        self.patience = patience
    }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        guard !state.withLock(\.isClosed) else { throw DBError.cancelled }
        return try await track(try await provider.openSession(for: config, purpose: purpose))
    }

    /// The protocol has an answer of its own, so nothing else would notice that this one is missing.
    func marked(_ config: ConnectionConfig) async throws -> ConnectionConfig { try await provider.marked(config) }

    /// Ends every session and returns when all of them ended. No other can open after this.
    func closeAll() async {
        let closers = state.withLock { state in
            state.isClosed = true
            return Array(state.closers.values)
        }
        await withTaskGroup { group in
            for close in closers { group.addTask { await close() } }
        }
    }

    private func track<Session: DatabaseSession>(_ session: Session) async throws -> any DatabaseSession {
        let id = UUID()
        let tracked = TrackedSession(session, patience: patience) { [weak self] in _ = self?.state.withLock { $0.closers.removeValue(forKey: id) } }
        let isTooLate = state.withLock { state in
            // Weak, because whoever opened it decides how long it lives.
            if !state.isClosed { state.closers[id] = { [weak tracked] in await tracked?.close() } }
            return state.isClosed
        }
        guard !isTooLate else {
            await tracked.close()
            throw DBError.cancelled
        }
        return tracked
    }
}
