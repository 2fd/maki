import Foundation

/// The language and the rules of a database. How it is reached is another matter: see `ConnectionService` (D12).
public enum Engine: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case postgres, mysql, sqlite, bigquery, redis, memcached, mongodb

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL"
        case .sqlite: "SQLite"
        case .bigquery: "BigQuery"
        case .redis: "Redis"
        case .memcached: "Memcached"
        case .mongodb: "MongoDB"
        }
    }

    /// Of its servers. `nil` for engines that are always reached through a `ConnectionService`.
    public var defaultPort: Int? {
        switch self {
        case .postgres: 5432
        case .mysql: 3306
        case .redis: 6379
        case .memcached: 11211
        case .mongodb: 27017
        case .sqlite, .bigquery: nil
        }
    }

    /// A connection can be to a host. The others always have a `ConnectionService`.
    public var hasServers: Bool { defaultPort != nil }
    public var isSQL: Bool { SQLDialect(engine: self) != nil }
    public var isKeyValue: Bool { self == .redis || self == .memcached }

    /// The databases of Redis only have a number, which says nothing by itself.
    public func databaseTitle(_ name: String) -> String { self == .redis ? "Database \(name)" : name }

    /// What one browsable object is called in the UI.
    public var objectNoun: (singular: String, plural: String) {
        switch self {
        case .postgres, .mysql, .sqlite, .bigquery: ("Table", "Tables")
        case .mongodb: ("Collection", "Collections")
        case .redis, .memcached: ("Key", "Keys")
        }
    }
}

// MARK: What an engine can do

extension Engine {
    /// The server says whether it has TLS before it starts, so trying it costs nothing. In the others the port either speaks TLS or it does not.
    public var negotiatesTLS: Bool {
        switch self {
        case .postgres, .mysql: true
        case .sqlite, .bigquery, .redis, .memcached, .mongodb: false
        }
    }

    /// Its objects have owners and permissions, and a dump has them too.
    public var hasOwners: Bool {
        switch self {
        case .postgres, .mysql: true
        case .sqlite, .bigquery, .redis, .memcached, .mongodb: false
        }
    }

    /// To replace the rows of a table that the file only fills, a restore empties it first (DMP-8).
    public var emptiesFilledTables: Bool {
        switch self {
        case .mysql, .sqlite: true
        case .postgres, .bigquery, .redis, .memcached, .mongodb: false
        }
    }

    /// A restore can put the objects of the file in the place of the ones that exist (DMP-8). With an SQL file of PostgreSQL, only what the
    /// file itself drops is replaced.
    public func replacesExisting(with format: DumpFormat) -> Bool {
        switch self {
        case .postgres: format != .sql
        case .mysql, .redis, .mongodb: true
        case .sqlite: format == .sqliteDatabase || format == .sql
        case .bigquery, .memcached: false
        }
    }
}
