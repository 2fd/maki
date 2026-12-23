import Foundation

/// Why a session is opened. Drivers must enforce `readOnly` in the server or refuse to connect (RO-3).
public enum SessionPurpose: Sendable, Hashable {
    case interactive(readOnly: Bool)
    /// Short-lived session for one agent request (RO-8).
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
    public init(rowLimit: Int? = nil, timeout: Duration? = nil) { self.rowLimit = rowLimit; self.timeout = timeout }
}

/// One live connection to a server. Implementations are actors: calls run one at a time, except `cancel`,
/// which must work while `execute` is suspended.
///
/// Cancelling the calling task has the same effect as `cancel()`.
public protocol DatabaseSession: AnyObject, Sendable {
    nonisolated var engine: Engine { get }
    nonisolated var purpose: SessionPurpose { get }
    var serverInfo: ServerInfo { get async }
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

    func listDatabases() async throws -> [String]
    /// Postgres has no `USE`: that driver reconnects internally.
    func useDatabase(_ name: String) async throws
    /// Schemas for Postgres (system schemas excluded); empty for other engines.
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

/// Implemented by Redis and Memcached sessions.
public protocol KeyValueSession: DatabaseSession {
    /// `pattern` uses glob syntax. `cursor` is `nil` for the first page.
    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage
    /// `nil` when the key does not exist.
    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail?
    func mutate(_ mutation: KeyMutation) async throws
}

/// Opens sessions, including tunnels and SRV lookups. `DBDrivers` has the real one; `DBDemo` an in-memory one.
public protocol SessionProviding: Sendable {
    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession
}
