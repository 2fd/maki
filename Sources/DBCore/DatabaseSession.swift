import Foundation

/// Why a session is opened. Drivers must enforce `readOnly` in the server where it can be done, or refuse to connect (RO-3), and say in
/// `readOnlyGuarantee` who enforces it.
public enum SessionPurpose: Sendable, Hashable {
    case interactive(readOnly: Bool)
    /// Short-lived session for one agent request (RO-8). It logs in with `ConnectionConfig.agentCredentials`, if there are any (D13).
    case agent(readOnly: Bool)

    public var isReadOnly: Bool {
        switch self {
        case .interactive(let readOnly), .agent(let readOnly): readOnly
        }
    }
}

public struct ExecuteOptions: Sendable, Hashable {
    /// Maximum rows per result; `nil` means no limit.
    public var rowLimit: Int?
    public var timeout: Duration?
    /// All the statements in one transaction, that is saved at the end or not at all. Only for sessions that can write: the others always undo theirs. A session
    /// of a service without transactions ignores it, so whoever sets it has to know (`ServiceKind.hasTransactions`).
    public var isAtomic: Bool
    public init(rowLimit: Int? = nil, timeout: Duration? = nil, isAtomic: Bool = false) {
        self.rowLimit = rowLimit
        self.timeout = timeout
        self.isAtomic = isAtomic
    }
}

/// One live connection to a server. Implementations are actors: calls run one at a time, except `cancel`,
/// which must work while `execute` is suspended.
///
/// Cancelling the calling task has the same effect as `cancel()`.
public protocol DatabaseSession: AnyObject, Sendable {
    nonisolated var engine: Engine { get }
    nonisolated var purpose: SessionPurpose { get }
    var serverInfo: ServerInfo { get async }
    /// Who enforces the read-only mode in this session, once it is connected (D14). Without one of its own, a session says `.unchecked`.
    var readOnlyGuarantee: ReadOnlyGuarantee { get async }
    /// Reading has a price, so the app reads nothing that nobody asked for (ATL-3). Only for what the connection does not say by itself: see
    /// `ServiceKind.chargesForReading`.
    var chargesForReading: Bool { get async }
    /// What the user can do in the current database. `nil` when the server does not say it.
    func userAccess() async throws -> UserAccess?
    /// Database (or Redis database number) in use.
    var currentDatabase: String? { get async }

    /// Runs user text exactly as given. Interactive sessions accept several statements and return one result each;
    /// on failure of statement N, throws and the earlier ones keep their effects. Read-only sessions reject more than one statement.
    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet]
    func cancel() async
    func ping() async throws
    func close() async
    /// False once the connection dropped.
    var isAlive: Bool { get async }

    /// Empty for a connection that is one database: then `currentDatabase` is `nil`, and nobody calls `useDatabase`. See
    /// `ConnectionConfig.hasDatabases`.
    func listDatabases() async throws -> [String]
    /// Postgres has no `USE`: that driver reconnects internally.
    func useDatabase(_ name: String) async throws
    /// Schemas for Postgres (system schemas excluded) and datasets for BigQuery; empty for other engines.
    func listSchemas() async throws -> [String]
    /// Tables, views and collections. Empty for key-value engines.
    func listObjects(schema: String?) async throws -> [ObjectInfo]
    func describe(_ object: ObjectRef) async throws -> ObjectStructure

    func browse(_ request: BrowseRequest) async throws -> ResultSet
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount

    /// Exact statements `apply` will run, for the preview (DAT-4).
    func preview(_ changes: ChangeSet) async throws -> [String]
    /// Applies everything in one transaction where the engine supports it; throws `DBError.conflict` when a change
    /// does not touch exactly one row, after rolling back (DAT-5).
    func apply(_ changes: ChangeSet) async throws
}

extension DatabaseSession {
    public var readOnlyGuarantee: ReadOnlyGuarantee { get async { .unchecked } }
    public var chargesForReading: Bool { get async { false } }
    public func userAccess() async throws -> UserAccess? { nil }
}

/// Implemented by Redis and Memcached sessions.
public protocol KeyValueSession: DatabaseSession {
    /// `pattern` uses glob syntax. `cursor` is `nil` for the first page.
    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage
    /// `nil` when the key does not exist.
    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail?
    func mutate(_ mutation: KeyMutation) async throws
}

/// Opens sessions, including tunnels and SRV lookups. `DBDrivers` has the real one; `DBDemo` an in-memory one.
///
/// `config` is the whole connection. The provider chooses the login that is for `purpose`: see `ConnectionConfig.forSession` (D13).
public protocol SessionProviding: Sendable {
    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession
    /// The connection for a request that somebody has to approve, with what tells the thing at its end from another one that takes its place
    /// meanwhile (APR-8). Only a file can be changed like that: a server says who it is with its certificate.
    /// - Throws: What `openSession` would for an agent, when it can be known without opening anything.
    func marked(_ config: ConnectionConfig) async throws -> ConnectionConfig
}

extension SessionProviding {
    public func marked(_ config: ConnectionConfig) async throws -> ConnectionConfig { config }
}
