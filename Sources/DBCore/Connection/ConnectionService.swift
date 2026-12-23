import Foundation

/// How a database is reached when it is not a server with hosts and ports of its own (D12).
public enum ConnectionService: Codable, Sendable, Hashable {
    /// A SQLite file of this Mac.
    case file(SQLiteFile)
    /// Cloudflare D1. The API token is the `password` of the connection.
    case d1(D1Database)
    /// Turso and every server that speaks Hrana. It is the only one that keeps a host, and just one; the token is the `password`.
    case libSQL
    case bigQuery(BigQueryProject)

    public var engine: Engine {
        switch self {
        case .file, .d1, .libSQL: .sqlite
        case .bigQuery: .bigquery
        }
    }

    /// The connection still says a host. The others are found without one.
    public var hasHost: Bool {
        switch self {
        case .libSQL: true
        case .file, .d1, .bigQuery: false
        }
    }
}

public struct SQLiteFile: Codable, Sendable, Hashable {
    /// Absolute. It is never in `ConnectionConfig.database`, which an agent can choose.
    public var path: String
    /// `mode=ro`
    public var isReadOnly: Bool
    /// `immutable=1`: nothing else writes the file, so it is read without locks. Only when the user asks for it.
    public var isImmutable: Bool
    /// Tells the file from any other one that takes its place while a request waits, which the path does not do (APR-8). With it, only that file is
    /// opened. It is part of a request and not of a connection: `SessionProviding.marked` sets it, and the vault does not keep it.
    public var mark: String?
    public init(path: String, isReadOnly: Bool = false, isImmutable: Bool = false, mark: String? = nil) {
        self.path = path
        self.isReadOnly = isReadOnly
        self.isImmutable = isImmutable
        self.mark = mark
    }

    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// The file itself when the path goes through a link: somebody can point a link to another file later, so agents, copies and restores do not use
    /// one (LITE-3). As it is when there is no such file, and when the only link is one of macOS. The disk can be on the network, so this can wait.
    public func withoutLinks() -> SQLiteFile {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let found = realpath(path, nil) else { return self }
        defer { free(found) }
        let real = String(cString: found)
        guard real != "/private" + path else { return self }
        return SQLiteFile(path: real, isReadOnly: isReadOnly, isImmutable: isImmutable, mark: mark)
    }
}

public struct D1Database: Codable, Sendable, Hashable {
    public var accountID: String
    public var databaseID: String
    public init(accountID: String, databaseID: String) { self.accountID = accountID; self.databaseID = databaseID }
}

public struct BigQueryProject: Codable, Sendable, Hashable {
    /// The one with the data.
    public var project: String
    /// For the tables that a query names without one. The datasets are the schemas of the project.
    public var dataset: String?
    /// Region of the jobs, as in `EU` or `us-east1`. `nil` lets BigQuery choose it.
    public var location: String?
    /// The one that pays for the queries. `nil` is `project`.
    public var billingProject: String?
    public init(project: String, dataset: String? = nil, location: String? = nil, billingProject: String? = nil) {
        self.project = project
        self.dataset = dataset
        self.location = location
        self.billingProject = billingProject
    }

    public var payingProject: String { billingProject ?? project }
}

/// Where a connection goes, for exhaustive switches. It is made from the other fields: nobody stores it.
public enum Endpoint: Sendable, Hashable {
    /// Only MongoDB and PostgreSQL use more than one, in the order to try them. Empty only if `ConnectionConfig.problem` says so.
    case servers([HostPort], usesSRV: Bool)
    case file(SQLiteFile)
    case d1(D1Database)
    case libSQL(HostPort)
    case bigQuery(BigQueryProject)
}

/// What the user picks in the form (SVC-1), and what icons stand for.
public enum ServiceKind: String, CaseIterable, Sendable, Hashable, Identifiable {
    case postgres, mysql, sqlite, d1, turso, bigquery, redis, memcached, mongodb

    public var id: String { rawValue }

    public var engine: Engine {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite, .d1, .turso: .sqlite
        case .bigquery: .bigquery
        case .redis: .redis
        case .memcached: .memcached
        case .mongodb: .mongodb
        }
    }

    public var displayName: String {
        switch self {
        case .d1: "Cloudflare D1"
        case .turso: "Turso"
        case .postgres, .mysql, .sqlite, .bigquery, .redis, .memcached, .mongodb: engine.displayName
        }
    }

    /// It charges by what a query reads, so the app reads nothing that nobody asked for: no counts and no samples (D1-4, BQ-5).
    public var chargesForReading: Bool {
        switch self {
        case .d1, .turso, .bigquery: true
        case .postgres, .mysql, .sqlite, .redis, .memcached, .mongodb: false
        }
    }

    /// `nil` for the ones without a host.
    public var defaultPort: Int? {
        switch self {
        case .turso: 443
        case .sqlite, .d1, .bigquery: nil
        case .postgres, .mysql, .redis, .memcached, .mongodb: engine.defaultPort
        }
    }
}

extension Engine {
    /// Of a connection that says nothing else.
    public var serviceKind: ServiceKind {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        case .redis: .redis
        case .memcached: .memcached
        case .mongodb: .mongodb
        }
    }
}

/// Why a connection cannot be used at all, whatever its server says. The text tells the user what to do.
///
/// The vault refuses to open with such a connection, so this only has what the rest of the app takes for granted. A rule that a connection
/// saved by an older version can break does not belong here.
public enum ConnectionProblem: Error, Sendable, Hashable {
    case missingHost, tooManyHosts
    case missingFile, relativePath
    case missingAccount, missingDatabaseID
    case missingProject
    /// The service is not of the engine, or the engine needs a service and has none.
    case wrongService
}

extension ConnectionProblem: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingHost: "Type a host."
        case .tooManyHosts: "Type only one host."
        case .missingFile: "Choose a database file."
        case .relativePath: "Type the whole path of the file, starting with “/”."
        case .missingAccount: "Type the account ID."
        case .missingDatabaseID: "Type the database ID."
        case .missingProject: "Type the project."
        case .wrongService: "The kind of connection does not match its settings. Add the connection again."
        }
    }
}

extension ConnectionConfig {
    public var endpoint: Endpoint {
        switch service {
        case nil: .servers(hosts, usesSRV: usesSRV)
        case .file(let file): .file(file)
        case .d1(let database): .d1(database)
        case .libSQL: hosts.first.map(Endpoint.libSQL) ?? .servers([], usesSRV: false)
        case .bigQuery(let project): .bigQuery(project)
        }
    }

    public var serviceKind: ServiceKind {
        switch service {
        case .file: .sqlite
        case .d1: .d1
        case .libSQL: .turso
        case .bigQuery: .bigquery
        case nil: engine.serviceKind
        }
    }

    /// The one check of whether a connection is complete, for the form, the repository, the vault and the session factory.
    public var problem: ConnectionProblem? {
        guard let service else {
            guard engine.hasServers else { return .wrongService }
            return hosts.isEmpty ? .missingHost : nil
        }
        guard service.engine == engine else { return .wrongService }
        switch service {
        case .file(let file):
            if file.path.isEmpty { return .missingFile }
            return file.path.hasPrefix("/") ? nil : .relativePath
        case .d1(let database): return database.accountID.isEmpty ? .missingAccount : database.databaseID.isEmpty ? .missingDatabaseID : nil
        case .libSQL: return hosts.isEmpty ? .missingHost : hosts.count > 1 ? .tooManyHosts : nil
        case .bigQuery(let project): return project.project.isEmpty ? .missingProject : nil
        }
    }

    /// `--database` and the list of databases mean something. A file, D1 and Turso are one database, and in BigQuery a query names the dataset.
    public var hasDatabases: Bool {
        switch endpoint {
        case .servers: engine != .memcached
        case .file, .d1, .libSQL, .bigQuery: false
        }
    }

    /// What SQLite calls the only database that it has. For titles and logs, which must not have the path of the file (D7).
    public var onlyDatabaseName: String? { !hasDatabases && engine == .sqlite ? "main" : nil }

    /// The address of each host, in their order, when the connection says it and nobody asks DNS: `hostaddr` of PostgreSQL (PG-2). Whoever is
    /// there gets the login, whatever the name of the host says. One can be empty.
    public var hostAddresses: [String] { service == nil && engine == .postgres ? HostList.addresses(in: options) : [] }

    /// As the vault keeps it: see `SQLiteFile.mark`.
    public var withoutFileMark: ConnectionConfig {
        guard case .file(var file) = service, file.mark != nil else { return self }
        var copy = self
        file.mark = nil
        copy.service = .file(file)
        return copy
    }

    // MARK: For people

    /// Where it goes, in a few words. A server is without the port that every one of its kind has: the start of the name is what tells one
    /// from another.
    public var placeName: String {
        switch endpoint {
        case .servers(let hosts, let usesSRV): hosts.first.map { (usesSRV || $0.port == engine.defaultPort ? $0.host : $0.description) + address(ofHostAt: 0) } ?? ""
        case .file(let file): file.name
        case .d1(let database): database.databaseID
        case .libSQL(let host): host.port == serviceKind.defaultPort ? host.host : host.description
        case .bigQuery(let project): project.dataset.map { "\(project.project).\($0)" } ?? project.project
        }
    }

    /// The same with everything that it has.
    public var placeDetail: String {
        switch endpoint {
        case .servers(let hosts, _):
            hosts.prefix(Self.namedHosts).enumerated().map { ($1.isSocket ? $1.host : $1.description) + address(ofHostAt: $0) }.joined(separator: ", ")
                + (hosts.count > Self.namedHosts ? " and \(hosts.count - Self.namedHosts) more" : "")
        case .file(let file): file.path
        case .d1(let database): "\(database.accountID)/\(database.databaseID)"
        case .libSQL(let host): host.description
        case .bigQuery(let project): [placeName, project.location].compactMap(\.self).joined(separator: ", ")
        }
    }

    private static let namedHosts = 5

    /// ` (203.0.113.6)`, or nothing when the name is all that there is. The driver refuses anything that is not an address.
    private func address(ofHostAt index: Int) -> String {
        let addresses = hostAddresses
        guard addresses.indices.contains(index), hosts.indices.contains(index), addresses[index] != hosts[index].host, HostList.isAddress(addresses[index]) else { return "" }
        return " (\(addresses[index]))"
    }

    // MARK: Same place, same login

    /// The same data at the end of the same path, whoever logs in. Staged changes and open sessions are only good for it.
    public func isSameTarget(as other: ConnectionConfig) -> Bool {
        hosts == other.hosts && (engine, endpoint, database, ssh, options) == (other.engine, other.endpoint, other.database, other.ssh, other.options)
    }

    public mutating func takeTarget(of other: ConnectionConfig) {
        (engine, service, hosts, usesSRV) = (other.engine, other.service, other.hosts, other.usesSRV)
        (database, ssh, options) = (other.database, other.ssh, other.options)
    }

    /// A session that is open would log in in the same way. The login of agents is not part of it: their sessions are always new (RO-8).
    public func hasSameLogin(as other: ConnectionConfig) -> Bool {
        (username, password, authentication, tls) == (other.username, other.password, other.authentication, other.tls)
    }

    /// Everything that a server must not get if it is meant for another one.
    public mutating func takeLogin(of other: ConnectionConfig) {
        (username, password, authentication, tls, agentCredentials) = (other.username, other.password, other.authentication, other.tls, other.agentCredentials)
    }
}
