import DBCore
import DBNet
import Synchronization

/// The tunnels of one session, from its first attempt to connect until it closes: one, or one for each server that a driver has to ask or
/// to try.
final class TunnelPassage: Sendable {
    private struct State {
        var opened: [HostPort: SSHTunnel] = [:]
        /// The server at the other end of each local port, also after its tunnel closed: an error can come later.
        var names: [HostPort: HostPort] = [:]
        /// What `tunnel(to:)` says instead of opening another one.
        var refusal: DBError?
    }

    private let ssh: SSHConfig
    private let pool: TunnelPool
    private let state = Mutex(State())

    init(ssh: SSHConfig, pool: TunnelPool) {
        self.ssh = ssh
        self.pool = pool
    }

    static var dropped: DBError { .connection("The SSH tunnel dropped.") }

    /// The one that is open, or a new one if it may open more.
    func tunnel(to server: HostPort) async throws -> SSHTunnel {
        let (known, refusal) = state.withLock { ($0.opened[server], $0.refusal) }
        if let known, known.isOpen { return known }
        if let refusal { throw refusal }
        let tunnel = try await pool.tunnel(through: ssh, to: server)
        // It may have closed meanwhile.
        let late = state.withLock { state in
            if state.refusal == nil { (state.opened[server], state.names[tunnel.localEndpoint]) = (tunnel, server) }
            return state.refusal
        }
        if let late { throw late }
        return tunnel
    }

    /// The tunnel that goes to `server`.
    func openedTunnel(to server: HostPort) -> SSHTunnel? { state.withLock { $0.opened[server] } }

    // MARK: After connecting

    /// Lets go of the ones that only served to choose a server.
    /// - Parameter staysOpen: The driver can connect again, or to another of its servers. If not, the session ends with its tunnel.
    func settle(on server: HostPort, staysOpen: Bool) {
        state.withLock { state in
            state.opened = state.opened.filter { $0.key == server }
            if !staysOpen { state.refusal = Self.dropped }
        }
    }

    /// Nobody else gets these, because nothing goes through them.
    func forget() { tunnels.forEach(pool.forget) }

    /// The driver may still have to ask the server to stop what was running.
    func close() {
        let opened = state.withLock { state in
            state.refusal = .connection("The session is closed.")
            defer { state.opened = [:] }
            return state.opened
        }
        opened.values.forEach(pool.linger)
    }

    private var tunnels: [SSHTunnel] { state.withLock { Array($0.opened.values) } }

    // MARK: Errors

    /// The drivers only know local ports, which say nothing to a person.
    func naming(_ error: DBError) -> DBError {
        state.withLock { $0.names }.reduce(error) { $0.naming($1.value, insteadOf: $1.key) }
    }

    /// Says why connecting failed in terms of the real servers and the SSH host.
    func explain(_ error: any Error) async -> any Error {
        guard let error = error as? DBError else { return error }
        let opened = state.withLock { $0.opened }, named = naming(error)
        switch error {
        case .connection, .timeout:
            // ssh needs up to 45 seconds to notice that the network is gone. The next attempt does not wait for that.
            forget()
        case .tls: opened.values.forEach(pool.linger)
        default:
            // The user may correct the password and try again.
            opened.values.forEach(pool.linger)
            return named
        }
        if case .timeout = error { return named.adding("“\(ssh.host)” may not be able to reach it.") }
        let findings = await Self.probe(opened.values.map(\.localEndpoint))
        if findings.contains(.nothingListens) { return DBError.tunnel("The SSH tunnel through “\(ssh.host)” dropped while connecting.") }
        guard findings == [.hangsUp] else { return named }
        let servers = opened.keys.map(\.description).sorted().joined(separator: ", ")
        return DBError.tunnel("The SSH tunnel through “\(ssh.host)” works, but the connection to \(servers) is closed at once. "
            + "Check the host and the port, and that “\(ssh.host)” can reach them.")
    }

    private enum Finding {
        /// `ssh` ended.
        case nothingListens
        /// `ssh` accepts connections before it knows whether the other side can reach the server. If it cannot, it just closes them.
        case hangsUp
        case staysOpen
    }

    private static func probe(_ endpoints: [HostPort]) async -> Set<Finding> {
        await withTaskGroup(of: Finding.self) { group in
            for endpoint in endpoints { group.addTask { await probe(endpoint) } }
            return await group.reduce(into: []) { $0.insert($1) }
        }
    }

    private static func probe(_ endpoint: HostPort) async -> Finding {
        let limit = Duration.seconds(1)
        guard let stream = try? await ByteStream.connect(to: endpoint, tls: TLSConfig(mode: .disable), tlsServerName: "", timeout: limit)
        else { return .nothingListens }
        defer { stream.close() }
        do {
            _ = try await withTimeout(limit, "") { try await stream.read(upTo: 1) }
            return .staysOpen
        } catch DBError.timeout, DBError.cancelled {
            return .staysOpen
        } catch {
            return .hangsUp
        }
    }
}

extension DBError {
    /// The local end of a tunnel says nothing to a person.
    func naming(_ server: HostPort, insteadOf localEndpoint: HostPort) -> DBError {
        mapMessage { $0.replacing(localEndpoint.description, with: server.description) }
    }

    func adding(_ advice: String) -> DBError { mapMessage { "\($0) \(advice)" } }

    /// The messages of this app. What a server or a parser said stays as it is.
    private func mapMessage(_ transform: (String) -> String) -> DBError {
        switch self {
        case .connection(let message): .connection(transform(message))
        case .authentication(let message): .authentication(transform(message))
        case .tls(let message): .tls(transform(message))
        case .tunnel(let message): .tunnel(transform(message))
        case .timeout(let message): .timeout(transform(message))
        case .outcomeUnknown(let message): .outcomeUnknown(transform(message))
        case .unsupported(let message): .unsupported(transform(message))
        case .conflict(let message): .conflict(transform(message))
        case .protocolViolation(let message): .protocolViolation(transform(message))
        case .server, .syntax, .cancelled, .file: self
        }
    }
}
