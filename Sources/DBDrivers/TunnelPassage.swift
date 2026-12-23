import DBCore
import DBNet
import Synchronization

/// The tunnels of one attempt to connect: one, or one for each MongoDB server that has to be asked for the primary.
final class TunnelPassage: Sendable {
    private let ssh: SSHConfig
    private let pool: TunnelPool
    private let opened = Mutex<[HostPort: SSHTunnel]>([:])

    init(ssh: SSHConfig, pool: TunnelPool) {
        self.ssh = ssh
        self.pool = pool
    }

    func tunnel(to server: HostPort) async throws -> SSHTunnel {
        let tunnel = try await pool.tunnel(through: ssh, to: server)
        opened.withLock { $0[server] = tunnel }
        return tunnel
    }

    /// The tunnel that the attempt went through to reach `server`.
    func openedTunnel(to server: HostPort) -> SSHTunnel? { opened.withLock { $0[server] } }

    /// Says what went wrong in terms of the real servers and the SSH host. The drivers only know local ports.
    func explain(_ error: any Error) async -> any Error {
        guard let error = error as? DBError else { return error }
        let opened = opened.withLock { $0 }
        let named = opened.reduce(error) { $0.naming($1.key, insteadOf: $1.value.localEndpoint) }
        switch error {
        case .connection, .timeout:
            // ssh needs up to 45 seconds to notice that the network is gone. The next attempt does not wait for that.
            opened.values.forEach(pool.forget)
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
