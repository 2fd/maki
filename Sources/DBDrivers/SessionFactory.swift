import DBCore
import DBMemcached
import DBMongo
import DBMySQL
import DBNet
import DBPostgres
import DBRedis
import DBSQLite
import Foundation
import System

/// Opens real sessions: picks the driver, looks up `mongodb+srv` names, finds the MongoDB primary and goes through SSH tunnels.
///
/// Use one for the whole app: sessions that need the same tunnel share it only within a factory.
public final class SessionFactory: SessionProviding {
    private let connectTimeout: Duration
    private let dns: DNSLookup
    private let tunnels: TunnelPool
    private let services: ServiceDrivers

    /// - Parameters:
    ///   - connectTimeout: To reach a server and log in, unless the connection says another one. With several PostgreSQL servers it is for each
    ///     of them. Opening a tunnel has a limit of its own, 30 seconds, because the SSH agent may be waiting for the user, and so has asking
    ///     a cloud for a password, 45 seconds.
    ///   - sshExecutable: Only replaced by tests.
    public convenience init(connectTimeout: Duration = .seconds(15), sshExecutable: URL = SSHTunnel.systemExecutable) {
        self.init(connectTimeout: connectTimeout, tunnels: TunnelPool(executable: sshExecutable))
    }

    init(connectTimeout: Duration = .seconds(15), dns: DNSLookup = DNSLookup(), tunnels: TunnelPool, services: ServiceDrivers = ServiceDrivers()) {
        self.connectTimeout = connectTimeout
        self.dns = dns
        self.tunnels = tunnels
        self.services = services
    }

    /// Every error is a `DBError`.
    ///
    /// The driver only gets the login that is for `purpose` (D13): see `ConnectionConfig.forSession`.
    public func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        if let problem = config.problem { throw DBError.connection("The connection is not complete. \(problem.localizedDescription)") }
        // SVC-2
        if let problem = config.parameterProblems.first { throw DBError.unsupported(problem.message) }
        try LoginRules.check(config, for: purpose)
        let config = config.forSession(purpose)
        do {
            return switch config.endpoint {
            case .servers: try await openServer(config, purpose)
            case .file: try await openService(config, purpose, services.file)
            case .d1: try await openService(config, purpose, services.d1)
            case .libSQL: try await openService(config, purpose, services.libSQL)
            case .bigQuery: try await openService(config, purpose, services.bigQuery)
            }
        } catch is CancellationError {
            throw DBError.cancelled
        }
    }

    /// Away from the threads of Swift concurrency, because the disk can be of a server that does not answer.
    public func marked(_ config: ConnectionConfig) async throws -> ConnectionConfig {
        guard case .file(let file) = config.service else { return config }
        var config = config
        config.service = .file(try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try SQLiteDriver.marked(file) }) }
        })
        return config
    }

    /// Whether a session of this process has this very file open as its database. While it does, closing any other descriptor of the file takes away
    /// the locks of the session, so whoever got one from somebody else has to keep it until this is false (LITE-3).
    public static func isOpenDatabase(_ file: FileDescriptor) -> Bool { SQLiteDriver.isOpen(file) }

    /// Stops every `ssh`. Call it when the app is about to quit: macOS does not end child processes with their parent.
    public func closeTunnels() { tunnels.closeAll() }

    // MARK: Services

    private func openService(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ connect: ServiceDrivers.Connect) async throws -> any DatabaseSession {
        guard config.ssh == nil else { throw DBError.unsupported("\(config.serviceKind.displayName) cannot be reached through an SSH tunnel.") }
        return try await connect(config, purpose, connectTimeout)
    }

    // MARK: Servers

    private func openServer(_ config: ConnectionConfig, _ purpose: SessionPurpose) async throws -> any DatabaseSession {
        // Before anybody has to log in to the SSH host for nothing.
        guard config.ssh == nil || !config.hosts.contains(where: \.isSocket) else {
            throw DBError.unsupported("A Unix socket is on this Mac, so it cannot be reached through an SSH tunnel.")
        }
        return switch config.engine {
        case .postgres: try await open(config, purpose, dialPostgres)
        case .mysql: try await open(config, purpose) { try await self.dial($0, $1, $2, MySQLSession.connect) }
        case .redis: try await open(config, purpose) { try await self.dial($0, $1, $2, RedisSession.connect) }
        case .memcached: try await open(config, purpose) { try await self.dial($0, $1, $2, MemcachedSession.connect) }
        case .mongodb: try await open(config, purpose, dialMongo)
        case .sqlite, .bigquery: throw DBError.unsupported("\(config.engine.displayName) has no servers to connect to.")
        }
    }

    /// Where to connect to reach a server: the local end of a tunnel. `nil` goes straight to it.
    private typealias Reach = @Sendable (_ server: HostPort) async throws -> HostPort

    /// Connects once, and says which server it reached.
    private typealias Dial<Session> = @Sendable (_ config: ConnectionConfig, _ purpose: SessionPurpose, _ reach: Reach?) async throws -> (session: Session, server: HostPort)

    private func open<Session: DatabaseSession>(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ dial: @escaping Dial<Session>) async throws -> any DatabaseSession {
        guard let ssh = config.ssh else { return try await dial(config, purpose, nil).session }
        let isInteractive = if case .interactive = purpose { true } else { false }
        let redial: TunneledSession<Session>.Dial = { [tunnels] in
            let passage = TunnelPassage(ssh: ssh, pool: tunnels)
            do {
                let (session, server) = try await dial(config, purpose) { try await passage.tunnel(to: $0).localEndpoint }
                passage.settle(on: server, staysOpen: isInteractive)
                return TunneledSession.Link(session: session, server: server, passage: passage)
            } catch {
                throw await passage.explain(error)
            }
        }
        return TunneledSession(try await redial(), dial: redial)
    }

    /// `connect` of the drivers that go to one server.
    private typealias Connect<Session> = @Sendable (
        _ config: ConnectionConfig, _ purpose: SessionPurpose, _ endpoint: HostPort, _ tlsServerName: String, _ connectTimeout: Duration
    ) async throws -> Session

    /// TLS always checks the name of the server, whatever the endpoint is (ENG-2).
    private func dial<Session>(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ reach: Reach?, to server: HostPort? = nil,
                               _ connect: Connect<Session>) async throws -> (session: Session, server: HostPort) {
        guard let server = server ?? config.primaryHost else { throw DBError.connection("The connection has no host.") }
        let endpoint = if let reach { try await reach(server) } else { server }
        return (try await connect(config, purpose, endpoint, server.host, connectTimeout), server)
    }

    /// Its driver chooses among the servers by itself, also when it connects again (PG-2).
    @Sendable private func dialPostgres(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ reach: Reach?) async throws -> (session: PostgresSession, server: HostPort) {
        let session = try await PostgresSession.connect(config: config, purpose: purpose, connectTimeout: connectTimeout, reach: reach)
        guard let server = await session.serverAddress ?? config.primaryHost else { throw DBError.connection("The connection has no host.") }
        return (session, server)
    }

    @Sendable private func dialMongo(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ reach: Reach?) async throws -> (session: MongoSession, server: HostPort) {
        let lookUp: MongoTopology.ServerLookup? = config.usesSRV ? { @Sendable in try await self.lookUpServers(of: config, within: $0) } : nil
        let config = if let lookUp { try await lookUp(min(connectTimeout, .seconds(10))) } else { config }
        // Every server has a tunnel of its own, and opening them counts too.
        let limit = reach == nil ? connectTimeout : connectTimeout + tunnels.timeout
        let server = try await MongoTopology.selectServer(for: config, purpose: purpose, connectTimeout: limit, reach: reach ?? { $0 })
        return try await dial(config, purpose, reach, to: server) {
            try await MongoSession.connect(config: $0, purpose: $1, endpoint: $2, tlsServerName: $3, connectTimeout: $4, lookUpAgain: lookUp)
        }
    }

    /// CON-8. `MongoTopology.resolve` refuses servers outside the domain of the name that was looked up.
    private func lookUpServers(of config: ConnectionConfig, within limit: Duration) async throws -> ConnectionConfig {
        let name = config.primaryHost?.host ?? ""
        async let servers = dns.srv(MongoTopology.srvRecordName(for: config), limit)
        async let options = dns.txt(name, limit)
        return try MongoTopology.resolve(config, srv: try await servers, txt: try await options)
    }
}

/// The system resolver. Tests bring their own answers.
struct DNSLookup: Sendable {
    var srv: @Sendable (_ name: String, _ timeout: Duration) async throws -> [SRVRecord] = { try await DNSResolver.srv($0, timeout: $1) }
    var txt: @Sendable (_ name: String, _ timeout: Duration) async throws -> [String] = { try await DNSResolver.txt($0, timeout: $1) }
}
