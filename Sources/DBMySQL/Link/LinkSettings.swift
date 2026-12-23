import DBCore
import DBNet
import Foundation

/// Everything needed to log in, as many times as needed: also to reconnect, and to stop a statement from another connection.
struct LinkSettings: Sendable {
    /// Of the connection: what people know, and what AWS signs.
    let server: HostPort
    /// Differs from `server` when a tunnel is open.
    let endpoint: HostPort
    let tls: TLSConfig
    let tlsServerName: String
    let isInteractive: Bool
    /// For one connection, login included.
    let connectTimeout: Duration
    private let login: Login

    private enum Login: Sendable {
        case stored(Credentials)
        case cloud(Authentication, username: String?, CloudLogins)
    }

    init(config: ConnectionConfig, endpoint: HostPort, tlsServerName: String, isInteractive: Bool, connectTimeout: Duration, logins: CloudLogins) throws {
        server = config.primaryHost ?? endpoint
        self.endpoint = endpoint
        tls = config.tls
        self.tlsServerName = tlsServerName
        self.isInteractive = isInteractive
        self.connectTimeout = Self.connectTimeout(in: config.options) ?? connectTimeout
        login = if let authentication = config.authentication {
            .cloud(authentication, username: config.username, logins)
        } else {
            .stored(try Credentials(username: config.username, password: config.password))
        }
        guard server.isSocket || endpoint.isSocket else { return }
        guard config.ssh == nil else { throw DBError.unsupported("A Unix socket is on this Mac, so it cannot be reached through an SSH tunnel.") }
        guard tls.mode == .disable || tls.mode == .prefer else {
            throw DBError.tls("A Unix socket has no TLS, because its traffic never leaves this Mac. Set the TLS mode to disable.")
        }
        guard config.authentication == nil else {
            throw DBError.authentication("A login with a cloud account needs TLS, and a Unix socket has none. Let the proxy log in by itself, or connect to the server.")
        }
    }

    /// `connect_timeout` is in seconds, and `connectTimeout`, of the drivers of Java and Node, in milliseconds.
    private static func connectTimeout(in options: [String: String]) -> Duration? {
        let seconds = options["connect_timeout"] ?? options["connect-timeout"]
            ?? options["connectTimeout"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { "\($0 / 1000 + ($0 % 1000 > 0 ? 1 : 0))" }
        // Less than this is a mistake in the unit, or fails with any server that is not near.
        return ConnectTimeout.parse(seconds).map { max($0, .seconds(2)) }
    }

    /// For one login. A cloud makes a new password, which can take longer than the server has to answer (PG-4): ask for it before connecting.
    func credentials() async throws -> Credentials {
        switch login {
        case .stored(let credentials): return credentials
        case .cloud(let authentication, let username, let logins):
            return try Credentials(username: username, password: try await logins.password(for: authentication, server: server, username: username, tls: tls))
        }
    }

    func openStream(_ prelude: MySQLStartTLS, timeout: Duration) async throws -> ByteStream {
        if endpoint.isSocket { return try await ByteStream.connect(toSocket: endpoint.host, timeout: timeout) }
        return try await ByteStream.connect(to: endpoint, tls: tls, tlsServerName: tlsServerName, prelude: prelude, timeout: timeout)
    }

    /// Adds what to do about a failure that a service explains badly, or not at all.
    func explain(_ error: any Error, _ credentials: Credentials) -> any Error {
        switch error {
        case DBError.timeout(let message) where isAuroraCluster:
            return DBError.timeout("\(message) Aurora is only reachable from its own network, unless it is public. And if this one pauses when nobody uses it, it needs "
                + "15 seconds or more to wake up: this attempt woke it, so try again. The parameter “connect_timeout” gives it more time.")
        case DBError.authentication(let message):
            guard case .cloud(let authentication, _, let logins) = login else { return error }
            // It may have ended before its time, and the next login needs another one.
            logins.forget(credentials.password)
            return DBError.authentication(message + (message.hasSuffix(".") ? " " : ". ") + Self.advice(for: authentication))
        default: return error
        }
    }

    /// `name.cluster-id…`, `name.cluster-ro-id…` and `name.cluster-custom-id…`. The names are only good for advice.
    private var isAuroraCluster: Bool {
        let host = server.host.lowercased()
        return (host.hasSuffix(".rds.amazonaws.com") || host.hasSuffix(".rds.amazonaws.com.cn")) && host.split(separator: ".").dropFirst().contains { $0.hasPrefix("cluster-") }
    }

    private static func advice(for authentication: Authentication) -> String {
        switch authentication {
        case .awsIAM:
            "Check that the user was created with “IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'”, that IAM is on in the database, and that your AWS account has the "
                + "permission “rds-db:connect” for this user."
        case .googleIAM, .google:
            "Check that the user exists in the instance with IAM and is written without “@” and what follows it, and that the account of gcloud is the same one and has the "
                + "permission “cloudsql.instances.login”."
        }
    }
}
