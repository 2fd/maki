import DBCore
import DBMemcached
import DBMongo
import DBMySQL
import DBNet
import DBPostgres
import DBRedis
import Foundation

/// Opens real sessions: picks the driver, looks up `mongodb+srv` names, finds the MongoDB primary and goes through SSH tunnels.
///
/// Use one for the whole app: sessions that need the same tunnel share it only within a factory.
public final class SessionFactory: SessionProviding {
    private let connectTimeout: Duration
    private let dns: DNSLookup
    private let tunnels: TunnelPool

    /// - Parameters:
    ///   - connectTimeout: To reach a server and log in. Opening a tunnel has a limit of its own, 30 seconds, because the
    ///     SSH agent may be waiting for the user.
    ///   - sshExecutable: Only replaced by tests.
    public convenience init(connectTimeout: Duration = .seconds(15), sshExecutable: URL = SSHTunnel.systemExecutable) {
        self.init(connectTimeout: connectTimeout, tunnels: TunnelPool(executable: sshExecutable))
    }

    init(connectTimeout: Duration = .seconds(15), dns: DNSLookup = DNSLookup(), tunnels: TunnelPool) {
        self.connectTimeout = connectTimeout
        self.dns = dns
        self.tunnels = tunnels
    }

    /// Every error is a `DBError`.
    public func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        guard !config.hosts.isEmpty else { throw DBError.connection("The connection has no host.") }
        do {
            return switch config.engine {
            case .postgres: try await open(config, purpose, PostgresSession.connect)
            case .mysql: try await open(config, purpose, MySQLSession.connect)
            case .redis: try await open(config, purpose, RedisSession.connect)
            case .memcached: try await open(config, purpose, MemcachedSession.connect)
            case .mongodb: try await open(config, purpose, MongoSession.connect)
            }
        } catch is CancellationError {
            throw DBError.cancelled
        }
    }

    /// Stops every `ssh`. Call it when the app is about to quit: macOS does not end child processes with their parent.
    public func closeTunnels() { tunnels.closeAll() }

    // MARK: Connecting

    /// `connect` of every driver.
    private typealias Connect<Session> = @Sendable (
        _ config: ConnectionConfig, _ purpose: SessionPurpose, _ endpoint: HostPort, _ tlsServerName: String, _ connectTimeout: Duration
    ) async throws -> Session

    /// Where to connect to reach a server.
    private typealias Reach = @Sendable (_ server: HostPort) async throws -> HostPort

    private func open<Session: DatabaseSession>(_ config: ConnectionConfig, _ purpose: SessionPurpose,
                                                _ connect: @escaping Connect<Session>) async throws -> any DatabaseSession {
        guard let ssh = config.ssh else { return try await dial(config, purpose, connect).session }
        let dial: TunneledSession<Session>.Dial = { [self] in
            let passage = TunnelPassage(ssh: ssh, pool: tunnels)
            do {
                let (session, server) = try await dial(config, purpose, connect) { try await passage.tunnel(to: $0).localEndpoint }
                return TunneledSession.Link(session: session, server: server, tunnel: passage.openedTunnel(to: server))
            } catch {
                throw await passage.explain(error)
            }
        }
        return TunneledSession(try await dial(), pool: tunnels, dial: dial)
    }

    /// TLS always checks the name of the server, whatever the endpoint is (ENG-2).
    private func dial<Session>(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ connect: Connect<Session>,
                               reach: @escaping Reach = { $0 }) async throws -> (session: Session, server: HostPort) {
        var config = config
        var server = config.primaryHost
        if config.engine == .mongodb {
            if config.usesSRV { config = try await lookUpServers(of: config) }
            // Every server has a tunnel of its own, and opening them counts too.
            let limit = config.ssh == nil ? connectTimeout : connectTimeout + tunnels.timeout
            server = try await MongoTopology.selectServer(for: config, purpose: purpose, connectTimeout: limit, reach: reach)
        }
        return (try await connect(config, purpose, try await reach(server), server.host, connectTimeout), server)
    }

    /// CON-8. `MongoTopology.resolve` refuses servers outside the domain of the name that was looked up.
    private func lookUpServers(of config: ConnectionConfig) async throws -> ConnectionConfig {
        let limit = min(connectTimeout, .seconds(10))
        async let servers = dns.srv(MongoTopology.srvRecordName(for: config), limit)
        async let options = dns.txt(config.primaryHost.host, limit)
        return try MongoTopology.resolve(config, srv: try await servers, txt: try await options)
    }
}

/// The system resolver. Tests bring their own answers.
struct DNSLookup: Sendable {
    var srv: @Sendable (_ name: String, _ timeout: Duration) async throws -> [SRVRecord] = { try await DNSResolver.srv($0, timeout: $1) }
    var txt: @Sendable (_ name: String, _ timeout: Duration) async throws -> [String] = { try await DNSResolver.txt($0, timeout: $1) }
}
