import DBCore

/// Where a demo database of SQL is. The engine gives the language, and this is what the service adds to it (D12): what it says of itself, who
/// guarantees that a session only reads, and what it counts. The words are the ones of the drivers.
struct DemoPlace: Sendable {
    enum CountedRows: Sendable { case none, ofWrites, all }

    let kind: ServiceKind
    let serverInfo: ServerInfo
    /// Of a session that only reads. The others promise nothing.
    let guarantee: ReadOnlyGuarantee
    /// What it says that a statement read, which some charge for (D1-4).
    let countedRows: CountedRows
    /// A file, a service and a project are only one.
    let hasDatabases: Bool

    init(_ config: ConnectionConfig, _ purpose: SessionPurpose) {
        kind = config.serviceKind
        hasDatabases = config.engine.hasServers
        let hasOwnLogin = if case .agent = purpose { config.agentCredentials != nil } else { false }
        switch kind {
        case .sqlite:
            (serverInfo, countedRows) = (.demo(.sqlite), .none)
            guarantee = .server(reason: "SQLite has the file open only to read, and refuses every statement that does more than that.")
        case .d1:
            (serverInfo, countedRows) = (ServerInfo(product: "Cloudflare D1", version: "API v4"), .all)
            guarantee = hasOwnLogin ? .server(reason: "Cloudflare refuses changes: the token can read D1, and it was refused for what needs D1 Edit.")
                : .app(reason: "This app blocks changes, but the token could make them. With a token that only has D1 Read, Cloudflare refuses them too.")
        case .turso:
            (serverInfo, countedRows) = (ServerInfo(product: "libSQL", version: "0.24.33"), .ofWrites)
            guarantee = hasOwnLogin ? .server(reason: "The server refuses changes: the token can read, and it was refused for what needs more than that.")
                : .app(reason: "This app blocks changes, but the token could make them. With a token that only reads, the server refuses them too.")
        case .bigquery:
            (serverInfo, countedRows) = (.demo(.bigquery), .none)
            guarantee = .server(reason: "BigQuery refuses every change with the token of this session. The app checked it when it connected.")
        case .postgres, .mysql:
            (serverInfo, countedRows) = (.demo(config.engine), .none)
            guarantee = .server(reason: "\(serverInfo.product) runs each statement in a read-only transaction, and confirms it every time.")
        case .redis, .memcached, .mongodb:
            (serverInfo, countedRows, guarantee) = (.demo(config.engine), .none, .unchecked)
        }
    }

    /// By the names of the users of `DemoData`.
    static func access(of config: ConnectionConfig) -> UserAccess? {
        guard config.serviceKind != .bigquery else { return nil }
        return ["shop_readonly", "reporting", "analyst"].contains(config.username) ? .readOnly : config.username == "root" ? .administrator : .readWrite
    }

    /// Without what this service does not say.
    func result(_ result: ResultSet) -> ResultSet {
        var result = result
        switch countedRows {
        case .all: break
        case .ofWrites where result.columns.isEmpty: break
        case .ofWrites, .none: result.rowsRead = nil
        }
        return result
    }

    /// D1 has nothing that lasts from one request to the next.
    func check(_ statement: DemoStatement) throws(DBError) {
        guard kind == .d1, ["begin", "commit", "end", "rollback", "savepoint", "release"].contains(statement.command) else { return }
        throw .unsupported("D1 has no transactions from outside of a Worker: it saves each statement when it ends. Remove BEGIN, COMMIT, ROLLBACK and SAVEPOINT. Nothing was run.")
    }
}
