import DBCore
import DBLanguage

/// What the server says that the user of a connection can do. MongoDB has no read-only sessions, so the only way for the server to stop
/// changes is a user that cannot make them.
enum UserPrivileges: Sendable, Hashable {
    /// Every action that the server allows only reads.
    case onlyReads
    /// It has an action that is not in the list of the ones that only read.
    case more
    /// The connection does not log in, and then a server without access control allows everything.
    case unauthenticated
    /// The server did not say it, or not in the expected way.
    case unknown

    /// The ones of the roles `read`, `readAnyDatabase` and `clusterMonitor`, and others that only look. Every change needs one that is not here:
    /// https://www.mongodb.com/docs/manual/reference/privilege-actions/
    private static let readActions: Set<String> = [
        "find", "changeStream", "collStats", "dbHash", "dbStats", "indexStats", "killCursors", "listCollections", "listDatabases", "listIndexes",
        "listSearchIndexes", "planCacheRead", "performRawDataOperations",
        "checkFreeMonitoringStatus", "connPoolStats", "getCmdLineOpts", "getDatabaseVersion", "getDefaultRWConcern", "getLog", "getParameter",
        "getShardMap", "getShardVersion", "hostInfo", "inprog", "listSessions", "listShards", "netstat", "replSetGetConfig", "replSetGetStatus",
        "serverStatus", "shardingState", "top", "viewRole", "viewUser",
    ]

    /// - Parameter connectionStatus: The reply with `showPrivileges`: https://www.mongodb.com/docs/manual/reference/command/connectionStatus/
    ///   Compatible servers may leave the privileges out, or say that there are none. That proves nothing.
    init(connectionStatus reply: MongoDocument) {
        guard let details = reply["authInfo"]?.documentValue, let users = details["authenticatedUsers"]?.arrayValue, !users.isEmpty,
              users.allSatisfy({ $0.documentValue?["user"]?.stringValue?.isEmpty == false }),
              let privileges = details["authenticatedUserPrivileges"]?.arrayValue, !privileges.isEmpty else { self = .unknown; return }
        var isEmpty = true
        for privilege in privileges {
            guard let actions = privilege.documentValue?["actions"]?.arrayValue else { self = .unknown; return }
            for action in actions {
                guard let name = action.stringValue else { self = .unknown; return }
                guard Self.readActions.contains(name) else { self = .more; return }
                isEmpty = false
            }
        }
        self = isEmpty ? .unknown : .onlyReads
    }

    /// What the reply of `connectionStatus` says for people.
    static func access(_ reply: MongoDocument) -> UserAccess? {
        switch UserPrivileges(connectionStatus: reply) {
        case .onlyReads: .readOnly
        case .more: privileges(reply).contains { $0.covers(nil) && !$0.actions.isDisjoint(with: ["createUser", "anyAction"]) } ? .administrator : .readWrite
        case .unauthenticated, .unknown: nil
        }
    }

    /// `nil` when the reply does not say what the user can do.
    static func table(_ name: String, in database: String, _ reply: MongoDocument) -> TablePrivileges? {
        switch UserPrivileges(connectionStatus: reply) {
        case .unauthenticated, .unknown: return nil
        case .onlyReads: return TablePrivileges(canInsert: false, canUpdate: false, canDelete: false)
        case .more:
            let actions = privileges(reply).filter { $0.covers((database, name)) }.reduce(into: Set<String>()) { $0.formUnion($1.actions) }
            func allow(_ action: String) -> Bool { actions.contains(action) || actions.contains("anyAction") }
            return TablePrivileges(canInsert: allow("insert"), canUpdate: allow("update"), canDelete: allow("remove"))
        }
    }

    private struct Privilege {
        var database: String?, collection: String?, isAnywhere: Bool
        var actions: Set<String>

        /// An empty name is any. `nil` asks for all of them: https://www.mongodb.com/docs/manual/reference/resource-document/
        func covers(_ place: (database: String, collection: String)?) -> Bool {
            if isAnywhere { return true }
            guard let database, let collection else { return false }
            guard let place else { return database.isEmpty }
            return (database.isEmpty || database == place.database) && (collection.isEmpty || collection == place.collection)
        }
    }

    private static func privileges(_ reply: MongoDocument) -> [Privilege] {
        (reply["authInfo"]?.documentValue?["authenticatedUserPrivileges"]?.arrayValue ?? []).compactMap { value in
            guard let privilege = value.documentValue, let resource = privilege["resource"]?.documentValue else { return nil }
            return Privilege(database: resource["db"]?.stringValue, collection: resource["collection"]?.stringValue, isAnywhere: resource["anyResource"] == .bool(true),
                             actions: Set((privilege["actions"]?.arrayValue ?? []).compactMap(\.stringValue)))
        }
    }

    var guarantee: ReadOnlyGuarantee {
        switch self {
        case .onlyReads: .server(reason: "The server lets this user read, and nothing else. The app checked it when it connected.")
        case .more: .app(reason: "This app blocks changes, and the server may accept them. A database user with the role readAnyDatabase can only read.")
        case .unauthenticated: .app(reason: "This app blocks changes. The connection has no user, so the server may accept them.")
        case .unknown: .app(reason: "This app blocks changes. The server did not say whether this user can make them.")
        }
    }
}
