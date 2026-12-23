import Foundation

public struct HostPort: Codable, Sendable, Hashable, CustomStringConvertible {
    public var host: String
    public var port: Int
    public init(host: String, port: Int) { self.host = host; self.port = port }
    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

public enum TLSMode: String, Codable, CaseIterable, Sendable {
    case disable, prefer, require
    case verifyCA = "verify-ca"
    case verifyFull = "verify-full"
}

public struct TLSConfig: Codable, Sendable, Hashable {
    public var mode: TLSMode
    /// PEM file with the CA to trust instead of the system roots.
    public var caCertificatePath: String?
    /// For servers that ask for a certificate of the client.
    public var clientIdentity: ClientIdentity?
    public init(mode: TLSMode = .prefer, caCertificatePath: String? = nil, clientIdentity: ClientIdentity? = nil) {
        self.mode = mode
        self.caCertificatePath = caCertificatePath
        self.clientIdentity = clientIdentity
    }
}

public struct SSHConfig: Codable, Sendable, Hashable {
    /// Host or alias from `~/.ssh/config`.
    public var host: String
    public var port: Int?
    public var username: String?
    public var identityFile: String?
    public init(host: String, port: Int? = nil, username: String? = nil, identityFile: String? = nil) {
        self.host = host
        self.port = port
        self.username = username
        self.identityFile = identityFile
    }
}

public enum ConnectionEnvironment: String, Codable, CaseIterable, Sendable {
    case local, development, staging, production
    public var displayName: String { rawValue.capitalized }
}

/// What agents can do through the CLI (D3).
public enum AgentAccess: String, Codable, CaseIterable, Sendable {
    case off, readOnly, readWrite

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .readOnly: "Read-only"
        case .readWrite: "Read & write"
        }
    }
    /// Higher means more privileges; raising it needs biometrics (SEC-2).
    public var privilege: Int { self == .off ? 0 : self == .readOnly ? 1 : 2 }
}

/// Protection for manual use (QRY-5).
public enum SafeMode: String, Codable, CaseIterable, Sendable {
    case off, confirmWrites, readOnly
}

public enum ConnectionColor: String, Codable, CaseIterable, Sendable {
    case gray, red, orange, yellow, green, teal, blue, purple, pink
}

public struct ConnectionConfig: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var engine: Engine
    /// Empty only with a `service` that has no host. Only MongoDB and PostgreSQL use more than one.
    public var hosts: [HostPort]
    /// `mongodb+srv`: `hosts[0].host` is the SRV name and its port is ignored (CON-8).
    public var usesSRV: Bool
    public var username: String?
    /// Or the token of a service.
    public var password: String?
    /// Database name, or the database number for Redis. `nil` for a service, which says it in `service`: an agent can choose this one.
    public var database: String?
    public var tls: TLSConfig
    public var ssh: SSHConfig?
    /// Remaining connection string parameters, keys as written (e.g. `authSource`, `replicaSet`).
    public var options: [String: String]
    public var environment: ConnectionEnvironment
    public var color: ConnectionColor
    public var group: String?
    /// Unique name used by the CLI: lowercase letters, digits, `-` and `_`.
    public var alias: String
    public var agentAccess: AgentAccess
    public var safeMode: SafeMode

    // These did not exist in the first version of the vault. They are optional, so that what it saved is read as it was (SVC-4).

    /// `nil` for a server with `hosts`.
    public var service: ConnectionService?
    /// `nil` for `username` and `password`.
    public var authentication: Authentication?
    /// `nil` when agents log in as the user does.
    public var agentCredentials: AgentCredentials?
    public var limits: QueryLimits?

    public init(id: UUID = UUID(), name: String, engine: Engine, hosts: [HostPort] = [], usesSRV: Bool = false, username: String? = nil,
                password: String? = nil, database: String? = nil, tls: TLSConfig = TLSConfig(), ssh: SSHConfig? = nil,
                options: [String: String] = [:], environment: ConnectionEnvironment = .local, color: ConnectionColor = .gray,
                group: String? = nil, alias: String = "", agentAccess: AgentAccess = .readOnly, safeMode: SafeMode = .off,
                service: ConnectionService? = nil, authentication: Authentication? = nil, agentCredentials: AgentCredentials? = nil,
                limits: QueryLimits? = nil) {
        precondition(!hosts.isEmpty || service?.hasHost == false, "a connection needs at least one host")
        self.id = id
        self.name = name
        self.engine = engine
        self.hosts = hosts
        self.usesSRV = usesSRV
        self.username = username
        self.password = password
        self.database = database
        self.tls = tls
        self.ssh = ssh
        self.options = options
        self.environment = environment
        self.color = color
        self.group = group
        self.alias = alias
        self.agentAccess = agentAccess
        self.safeMode = safeMode
        self.service = service
        self.authentication = authentication
        self.agentCredentials = agentCredentials
        self.limits = limits
    }

    /// `nil` for a service without a host.
    public var primaryHost: HostPort? { hosts.first }
}

extension ConnectionConfig: Redacted {
    public var description: String { "\(name) (\(serviceKind.displayName)\(hosts.isEmpty ? "" : ", " + hosts.map(\.description).joined(separator: ",")))" }
}
