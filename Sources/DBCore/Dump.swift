import Foundation
import System

// MARK: What to dump and restore (DMP-*)

public enum DumpFormat: String, Sendable, Hashable, Codable, CaseIterable {
    /// `pg_dump --format=custom`, read by `pg_restore`.
    case postgresCustom
    /// SQL text, for PostgreSQL, MySQL and SQLite.
    case sql
    /// `mongodump --archive`, without compression.
    case mongoArchive
    /// JSON lines with the serialized value of each key. See `docs/redis-dump.md`.
    case redisKeys
    /// A SQLite database file, made by SQLite itself (DMP-14, DMP-15).
    case sqliteDatabase

    public var fileExtension: String {
        switch self {
        case .postgresCustom: "dump"
        case .sql: "sql"
        case .mongoArchive: "archive"
        case .redisKeys: "redisdump"
        case .sqliteDatabase: "db"
        }
    }

    /// The first one is the default. Empty for engines without dumps.
    public static func supported(by engine: Engine) -> [DumpFormat] {
        switch engine {
        case .postgres: [.postgresCustom, .sql]
        case .mysql: [.sql]
        case .mongodb: [.mongoArchive]
        case .redis: [.redisKeys]
        case .sqlite: [.sqliteDatabase, .sql]
        case .bigquery, .memcached: []
        }
    }
}

extension Engine {
    /// Why it has no dumps, for people. `nil` if it has.
    public var missingDumpsReason: String? {
        guard DumpFormat.supported(by: self).isEmpty else { return nil }
        return switch self {
        case .memcached: "\(displayName) has no dumps, because its servers do not list all their keys."
        case .bigquery: "\(displayName) has no dumps. Export its tables and results as CSV or JSON."
        case .postgres, .mysql, .sqlite, .redis, .mongodb: "This app cannot make or restore dumps of \(displayName) yet."
        }
    }
}

extension ConnectionConfig {
    /// What this connection can dump and restore: D1 and Turso cannot give or take a database file. The first one is the default.
    public var dumpFormats: [DumpFormat] {
        let formats = DumpFormat.supported(by: engine)
        return switch serviceKind {
        case .d1, .turso: formats.filter { $0 != .sqliteDatabase }
        case .postgres, .mysql, .sqlite, .bigquery, .redis, .memcached, .mongodb: formats
        }
    }
}

public enum DumpContent: String, Sendable, Hashable, Codable, CaseIterable {
    case structureAndData, structureOnly, dataOnly
}

public struct DumpRequest: Sendable, Hashable, Codable {
    public var format: DumpFormat
    /// `nil` is the whole database. Tables, views or collections otherwise.
    public var objects: [ObjectRef]?
    public var content: DumpContent
    public init(format: DumpFormat, objects: [ObjectRef]? = nil, content: DumpContent = .structureAndData) {
        self.format = format
        self.objects = objects
        self.content = content
    }
}

public struct RestoreOptions: Sendable, Hashable, Codable {
    /// Drops what the dump has before creating it; for Redis, replaces the keys that exist.
    public var replacesExisting: Bool
    /// Leaves out owners and privileges, which name roles that may not exist in the target.
    public var skipsOwnership: Bool
    public init(replacesExisting: Bool = false, skipsOwnership: Bool = true) {
        self.replacesExisting = replacesExisting
        self.skipsOwnership = skipsOwnership
    }
}

public struct DumpProgress: Sendable, Hashable {
    /// Table, collection or phase in progress, for people.
    public var current: String?
    /// Keys, for Redis.
    public var completedObjects: Int
    public var totalObjects: Int?
    /// Bytes written to or read from the file.
    public var bytes: Int64
    /// Size of the file, when restoring.
    public var totalBytes: Int64?
    public init(current: String? = nil, completedObjects: Int = 0, totalObjects: Int? = nil, bytes: Int64 = 0, totalBytes: Int64? = nil) {
        self.current = current
        self.completedObjects = completedObjects
        self.totalObjects = totalObjects
        self.bytes = bytes
        self.totalBytes = totalBytes
    }
}

public typealias DumpProgressHandler = @Sendable (DumpProgress) -> Void

public struct DumpReport: Sendable, Hashable {
    /// 0 for Redis, which has only keys.
    public var objects: Int
    /// Rows, documents or keys; `nil` when the tool does not say.
    public var items: Int?
    /// Written to the file, or read from it. A restore that was stopped, and that knows what it did until then, answers with less than the
    /// size of the file instead of throwing `DBError.cancelled`.
    public var bytes: Int64
    /// What the copy leaves out, or what the restore could not do. Never empty when the result is not complete.
    public var warnings: [String]
    public init(objects: Int, items: Int? = nil, bytes: Int64, warnings: [String] = []) {
        self.objects = objects
        self.items = items
        self.bytes = bytes
        self.warnings = warnings
    }
}

/// What a file says about itself, read without a connection.
public struct DumpInspection: Sendable, Hashable, Codable {
    public var format: DumpFormat
    /// `nil` when an SQL file does not tell which engine it is for.
    public var engine: Engine?
    /// For example `PostgreSQL 17.5`.
    public var source: String?
    public var database: String?
    /// Names of tables, views and collections, in the order of the file.
    public var objects: [String]
    /// Keys, for Redis.
    public var items: Int?
    /// It can take away or change what the target already has: it drops, empties or writes over something.
    public var isDestructive: Bool
    /// The statements that are not usual in a dump, and everything else that the user should know before a restore.
    public var warnings: [String]
    /// False when it only has rows, so `RestoreOptions.replacesExisting` has no definition to put in the place of what it drops.
    public var canReplace: Bool
    /// It has rows for tables that it does not create, or creates only if they are missing. They are added to the ones that the tables already
    /// have, and the triggers of these run. The warnings name the tables.
    public var addsRows: Bool
    /// What it drops and creates again, as in `Drops and creates again 6 tables.` It is what a dump usually does, so it is not a warning.
    public var replacement: String?
    public init(format: DumpFormat, engine: Engine? = nil, source: String? = nil, database: String? = nil, objects: [String] = [], items: Int? = nil,
                isDestructive: Bool = false, warnings: [String] = [], canReplace: Bool = true, addsRows: Bool = false, replacement: String? = nil) {
        self.format = format
        self.engine = engine
        self.source = source
        self.database = database
        self.objects = objects
        self.items = items
        self.isDestructive = isDestructive
        self.warnings = warnings
        self.canReplace = canReplace
        self.addsRows = addsRows
        self.replacement = replacement
    }

    /// The last three did not exist in the first version of the app, which saved inspections too.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(DumpFormat.self, forKey: .format)
        engine = try values.decodeIfPresent(Engine.self, forKey: .engine)
        source = try values.decodeIfPresent(String.self, forKey: .source)
        database = try values.decodeIfPresent(String.self, forKey: .database)
        objects = try values.decode([String].self, forKey: .objects)
        items = try values.decodeIfPresent(Int.self, forKey: .items)
        isDestructive = try values.decode(Bool.self, forKey: .isDestructive)
        warnings = try values.decode([String].self, forKey: .warnings)
        canReplace = try values.decodeIfPresent(Bool.self, forKey: .canReplace) ?? true
        addsRows = try values.decodeIfPresent(Bool.self, forKey: .addsRows) ?? false
        replacement = try values.decodeIfPresent(String.self, forKey: .replacement)
    }
}

// MARK: Who does it

/// A session that can write and read dumps. The session belongs to the dump: it does nothing else meanwhile, and is closed after it.
/// Cancelling the task stops the work in the server too. Dumping needs only a read-only session (DMP-3).
public protocol DumpingSession: DatabaseSession {
    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport
    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport
}

/// Whether an operation can start, before asking anything to the user.
public enum DumpAvailability: Sendable, Hashable {
    case available
    /// What is missing and how to get it, for people.
    case unavailable(String)
}

/// Dumps and restores with a connection. `DBDump` has the real one; `DBDemo` an in-memory one.
///
/// It cannot tell who asks, so the login is a matter of the caller: `config` must come from `ConnectionConfig.forSession`, with the purpose of
/// the user or of the agent (D13).
public protocol DumpProviding: Sendable {
    /// For a dump.
    func availability(of format: DumpFormat, for config: ConnectionConfig) async -> DumpAvailability
    /// For a restore, which may need another tool than a dump, and one that knows how this file is written. Never runs anything from it.
    func availability(restoring file: FileDescriptor, for config: ConnectionConfig) async -> DumpAvailability
    /// The database is the one in `config`. Writes from the current position of the file and does not close it.
    func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: FileDescriptor, progress: @escaping DumpProgressHandler) async throws -> DumpReport
    /// Never runs anything from the file. The file must be a regular one.
    func inspect(_ file: FileDescriptor) async throws -> DumpInspection
    /// Restores exactly the bytes of `file`. The caller guarantees that nobody else can change them (DMP-6).
    func restore(_ file: FileDescriptor, into config: ConnectionConfig, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport
}

extension DumpProviding {
    /// For whoever needs the same in both directions.
    public func availability(restoring file: FileDescriptor, for config: ConnectionConfig) async -> DumpAvailability {
        guard let format = config.dumpFormats.first else { return .available }
        return await availability(of: format, for: config)
    }
}
