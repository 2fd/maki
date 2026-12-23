import DBCore
import DBNet
import Foundation
import Synchronization

/// Shares one `ssh` among the sessions that reach the same server through the same SSH host (ENG-2).
///
/// The pool does not own the tunnels: whoever uses one keeps it, and the last one to let go stops `ssh`.
final class TunnelPool: Sendable {
    private struct Route: Hashable {
        let ssh: SSHConfig
        let server: HostPort
    }

    private struct Entry {
        weak var tunnel: SSHTunnel?
        var opening: SharedWork<SSHTunnel>?
        var isInUse: Bool { tunnel != nil || opening?.canBeJoined == true }
    }

    private struct State {
        var entries: [Route: Entry] = [:]
        /// Not given to anybody else, but still in use. Kept to close them when the app quits.
        var forgotten: [Entry] = []
    }

    private enum Found {
        case open(SSHTunnel)
        case opening(SharedWork<SSHTunnel>)
    }

    private let executable: URL
    /// To open a tunnel.
    let timeout: Duration
    private let lingerTime: Duration
    private let state = Mutex(State())

    /// - Parameter lingerTime: Longer than the drivers take to ask a server to stop the work of a session that was closed: up to
    ///   10 seconds, on a connection of their own.
    init(executable: URL = SSHTunnel.systemExecutable, timeout: Duration = .seconds(30), lingerTime: Duration = .seconds(15)) {
        self.executable = executable
        self.timeout = timeout
        self.lingerTime = lingerTime
    }

    /// A tunnel to `server`, which stays open while the caller keeps it.
    func tunnel(through ssh: SSHConfig, to server: HostPort) async throws -> SSHTunnel {
        let route = Route(ssh: ssh, server: server)
        while true {
            guard !Task.isCancelled else { throw DBError.cancelled }
            let opening: SharedWork<SSHTunnel>
            switch find(route) {
            case .open(let tunnel): return tunnel
            case .opening(let work): opening = work
            }
            guard let tunnel = try await opening.value() else { continue }
            state.withLock { state in
                if state.entries[route]?.opening === opening { state.entries[route] = Entry(tunnel: tunnel) }
            }
            return tunnel
        }
    }

    private func find(_ route: Route) -> Found {
        state.withLock { state in
            state.entries = state.entries.filter { $0.value.isInUse }
            if let tunnel = state.entries[route]?.tunnel, tunnel.isOpen { return .open(tunnel) }
            if let opening = state.entries[route]?.opening, opening.canBeJoined { return .opening(opening) }
            let opening = SharedWork { [timeout, executable] in
                try await SSHTunnel.open(route.ssh, to: route.server, timeout: timeout, executable: executable)
            }
            state.entries[route] = Entry(opening: opening)
            return .opening(opening)
        }
    }

    /// Keeps the tunnel open for a while after its session closed.
    func linger(_ tunnel: SSHTunnel) {
        Task { [lingerTime] in
            try? await Task.sleep(for: lingerTime)
            withExtendedLifetime(tunnel) {}
        }
    }

    /// Gives this tunnel to nobody else. The sessions that use it keep it.
    func forget(_ tunnel: SSHTunnel) {
        state.withLock { state in
            guard let route = state.entries.first(where: { $0.value.tunnel === tunnel })?.key else { return }
            state.entries[route] = nil
            state.forgotten = state.forgotten.filter(\.isInUse) + [Entry(tunnel: tunnel)]
        }
    }

    /// Stops every `ssh`, no matter who uses it.
    func closeAll() {
        let all = state.withLock { state in
            defer { state = State() }
            return Array(state.entries.values) + state.forgotten
        }
        for entry in all {
            entry.opening?.cancel()
            entry.tunnel?.close()
        }
    }
}
