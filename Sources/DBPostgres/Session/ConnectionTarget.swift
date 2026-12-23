import DBCore
import DBNet
import Foundation
import Network
import Synchronization

/// Where and how to connect, kept to reconnect, to change database and to send cancel requests.
struct ConnectionTarget: Sendable {
    /// Gives the address to connect to for the one of a server: the local end of a tunnel, for example.
    typealias Reach = @Sendable (HostPort) async throws -> HostPort

    let config: ConnectionConfig
    let parameters: LoginParameters
    /// In the order to try them.
    let servers: [ServerAddress]
    /// For each server, login included.
    let connectTimeout: Duration
    let logins: CloudLogins
    private let reach: Reach?
    /// Instead of the name of the server.
    private let tlsServerName: String?

    /// To all the servers of the connection.
    init(config: ConnectionConfig, connectTimeout: Duration, logins: CloudLogins, reach: Reach?) throws(DBError) {
        parameters = try LoginParameters(config)
        servers = try ServerAddress.list(config.hosts, hostaddr: parameters.hostaddr)
        self.config = config
        self.connectTimeout = parameters.connectTimeout ?? connectTimeout
        self.logins = logins
        self.reach = reach
        tlsServerName = nil
        try checkTunnel()
    }

    /// To `endpoint`, whatever the connection says, unless it is the first of its servers: then to all of them.
    init(config: ConnectionConfig, endpoint: HostPort, tlsServerName: String, connectTimeout: Duration, logins: CloudLogins) throws(DBError) {
        parameters = try LoginParameters(config)
        let isTunnel = endpoint != config.primaryHost
        let hasOneServer = isTunnel || config.hosts.count == 1 && parameters.hostaddr == nil
        servers = isTunnel ? [ServerAddress(config.primaryHost ?? endpoint)] : try ServerAddress.list(config.hosts, hostaddr: parameters.hostaddr)
        self.config = config
        self.connectTimeout = parameters.connectTimeout ?? connectTimeout
        self.logins = logins
        let tunnel: Reach = { _ in endpoint }
        reach = isTunnel ? tunnel : nil
        self.tlsServerName = hasOneServer ? tlsServerName : nil
        try checkTunnel()
    }

    private func checkTunnel() throws(DBError) {
        guard config.ssh != nil, servers.contains(where: \.endpoint.isSocket) else { return }
        throw .unsupported("A Unix socket is on this Mac, so it cannot be reached through an SSH tunnel.")
    }

    /// Like libpq, the account name of the Mac when the connection has none.
    var user: String { config.username.flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName() }

    /// Opening a tunnel can take longer than the server has to answer.
    func route(to server: ServerAddress) async throws -> ServerRoute {
        let endpoint = if let reach { try await reach(server.endpoint) } else { server.endpoint }
        return ServerRoute(server: server, endpoint: endpoint, tlsServerName: tlsServerName ?? server.server.host, startsWithTLS: parameters.startsWithTLS)
    }

    /// The password for one login. A cloud makes a new one, which can take longer than the server has to answer (PG-4).
    func password(for server: ServerAddress) async throws -> String? {
        guard let authentication = config.authentication else { return config.password }
        guard !server.endpoint.isSocket else {
            throw DBError.authentication("A login with a cloud account needs TLS, and a Unix socket has none. Let the proxy log in by itself, or connect to the server.")
        }
        // The name and not the address, because AWS signs it.
        return try await logins.password(for: authentication, server: server.server, username: config.username, tls: config.tls)
    }
}

/// The way to one server, once it is known. A cancel request has to follow the same one.
struct ServerRoute: Sendable, Hashable {
    let server: ServerAddress
    /// Differs from the address of `server` when a tunnel is open.
    let endpoint: HostPort
    let tlsServerName: String
    let startsWithTLS: Bool

    var service: ManagedService { ManagedService(server.server) }

    /// Nobody can listen on the way to a loopback address, which is also where tunnels start.
    var isLoopback: Bool {
        endpoint.isSocket || endpoint.host.lowercased() == "localhost" || IPv4Address(endpoint.host)?.rawValue.first == 127
            || IPv6Address(endpoint.host)?.isLoopback == true
    }

    func openStream(tls: TLSConfig, timeout: Duration) async throws -> ByteStream {
        guard !endpoint.isSocket else {
            guard tls.mode == .disable || tls.mode == .prefer else {
                throw DBError.tls("A Unix socket has no TLS, because its traffic never leaves this Mac. Set the TLS mode to disable.")
            }
            let folder = endpoint.host.hasSuffix("/") ? endpoint.host : endpoint.host + "/"
            return try await ByteStream.connect(toSocket: "\(folder).s.PGSQL.\(endpoint.port)", timeout: timeout)
        }
        return try await ByteStream.connect(to: endpoint, tls: tls, tlsServerName: tlsServerName, prelude: startsWithTLS ? nil : SSLRequestPrelude(),
                                            applicationProtocol: startsWithTLS ? "postgresql" : nil, timeout: timeout)
    }
}

// MARK: Servers that cannot cancel

extension ConnectionTarget {
    private struct Place: Hashable { let connection: ConnectionConfig.ID, hosts: [HostPort] }
    /// For the whole app and not for one session, because each request of an agent has its own.
    private static let ignorers = Mutex<Set<Place>>([])
    private var place: Place { Place(connection: config.id, hosts: config.hosts) }

    /// The server takes a `CancelRequest` and goes on as if nothing had happened, as some proxies do.
    var ignoresCancelling: Bool { Self.ignorers.withLock { $0.contains(place) } }
    func rememberThatItIgnoresCancelling() { Self.ignorers.withLock { _ = $0.insert(place) } }
}
