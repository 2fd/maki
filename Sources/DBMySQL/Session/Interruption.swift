import DBCore
import DBNet
import Synchronization

/// Stops the statement that is running on a connection, with `KILL QUERY` on another one (ENG-3).
final class Interruption: Sendable {
    enum Reason: Sendable {
        case cancelled, timeout
        /// Nobody wants the rest of the rows.
        case rowLimit
    }

    struct Pace: Sendable {
        /// After this long without an end, the connection is closed.
        var patience = Duration.seconds(8)
        /// Instead of `patience`, for a write that the server agreed to stop: undoing what it did takes time, and closing the
        /// connection would also end the transaction around it.
        var undoPatience = Duration.seconds(60)
        /// Between orders: a server ignores one that arrives before the statement starts.
        var interval = Duration.seconds(2)
        /// The rest of a result that is a little over the limit arrives sooner than a new connection opens.
        var limitGrace = Duration.milliseconds(200)
    }

    private struct State {
        var reason: Reason?
        var isFinished = false
        /// An order is on its way, so the server may act on it at any moment.
        var isOrdering = false
        var wasDelivered = false
        var killer: Task<Void, Never>?
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())
    private let link: MySQLLink
    private let killer: Killer
    private let pace: Pace
    private let isRead: Bool

    init(of link: MySQLLink, by killer: Killer, isRead: Bool, pace: Pace) {
        self.link = link
        self.killer = killer
        self.isRead = isRead
        self.pace = pace
    }

    /// The first reason wins. Does nothing once the statement finished.
    func request(_ reason: Reason) {
        state.withLock { state in
            guard state.reason == nil, !state.isFinished else { return }
            state.reason = reason
            state.killer = Task { await self.stop(after: reason == .rowLimit ? pace.limitGrace : .zero) }
        }
    }

    /// Call when the statement ended, however it did. `mayLinger` means that an order got through and could stop the next
    /// statement instead.
    func finish() async -> (reason: Reason?, mayLinger: Bool) {
        await withCheckedContinuation { continuation in
            let isOrdering = state.withLock { state in
                state.isFinished = true
                state.killer?.cancel()
                if state.isOrdering { state.waiter = continuation }
                return state.isOrdering
            }
            if !isOrdering { continuation.resume() }
        }
        return state.withLock { ($0.reason, $0.wasDelivered) }
    }

    private func stop(after grace: Duration) async {
        let watchdog = Task {
            try await Task.sleep(for: pace.patience)
            if !isRead, state.withLock({ $0.wasDelivered }) { try await Task.sleep(for: pace.undoPatience - pace.patience) }
            if state.withLock({ !$0.isFinished }) { link.close() }
        }
        defer { watchdog.cancel() }
        try? await Task.sleep(for: grace)
        while !Task.isCancelled {
            if let connection = await killer.connect() {
                let isNeeded = state.withLock { state in
                    state.isOrdering = !state.isFinished
                    return state.isOrdering
                }
                guard isNeeded else { return await connection.quit() }
                let outcome = await killer.order(on: connection)
                if outcome == .unknown { link.close() }
                let waiter = state.withLock { state in
                    state.isOrdering = false
                    state.wasDelivered = state.wasDelivered || outcome == .delivered
                    return state.waiter.take()
                }
                waiter?.resume()
            }
            try? await Task.sleep(for: pace.interval)
        }
    }
}

/// Opens connections that only carry a `KILL QUERY`.
struct Killer: Sendable {
    enum Outcome: Sendable { case refused, delivered, unknown }

    let connectionID: UInt64
    let settings: LinkSettings

    /// Never abandoned halfway, not even when nobody needs it any more: MySQL blocks a host that leaves many logins
    /// unfinished (`max_connect_errors`).
    func connect() async -> MySQLLink? {
        await Task { try? await MySQLLink.connect(settings, as: try await settings.credentials(), database: nil, timeout: .seconds(5)) }.value
    }

    func order(on connection: MySQLLink) async -> Outcome {
        let answer = Task { try await withTimeout(.seconds(5), "") { try await connection.query("KILL QUERY \(connectionID)") } }
        do {
            _ = try await answer.value
            await connection.quit()
            return .delivered
        } catch DBError.server {
            await connection.quit()
            return .refused
        } catch {
            return .unknown
        }
    }
}
