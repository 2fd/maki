import DBCore

/// How the demo data looks in each engine.
struct DemoTraits: Sendable {
    /// Where the tables are. `nil` for engines without schemas.
    var mainSchema: String?
    var hasMaterializedViews: Bool
    /// The default order and comparisons of its texts.
    var ignoresCase: Bool
    var sortsNullFirst: Bool
    /// What the server says that a statement did, as `SELECT 3`.
    var hasCommandTags: Bool
    /// After a date with its time.
    var timeZoneSuffix: String
    /// First words of the statements that only read, and of the others.
    var reads: Set<String>
    var writes: Set<String>

    static let postgres = Self(mainSchema: "public", hasMaterializedViews: true, ignoresCase: false, sortsNullFirst: false, hasCommandTags: true, timeZoneSuffix: "+00",
                               reads: serverReads, writes: serverWrites)
    static let mysql = Self(mainSchema: nil, hasMaterializedViews: false, ignoresCase: true, sortsNullFirst: true, hasCommandTags: false, timeZoneSuffix: "",
                            reads: serverReads, writes: serverWrites)
    static let sqlite = Self(mainSchema: nil, hasMaterializedViews: false, ignoresCase: false, sortsNullFirst: true, hasCommandTags: false, timeZoneSuffix: "",
                             reads: ["select", "with", "values", "explain", "pragma"],
                             writes: ["insert", "update", "delete", "replace", "create", "alter", "drop", "begin", "commit", "end", "rollback", "savepoint", "release", "vacuum",
                                      "analyze", "reindex", "attach", "detach"])
    static let bigquery = Self(mainSchema: "shop", hasMaterializedViews: true, ignoresCase: false, sortsNullFirst: true, hasCommandTags: true, timeZoneSuffix: " UTC",
                               reads: ["select", "with", "from"],
                               writes: ["insert", "update", "delete", "merge", "truncate", "create", "alter", "drop", "begin", "commit", "rollback", "declare", "set", "call",
                                        "if", "execute", "export", "load", "grant", "revoke"])

    private static let serverReads: Set = ["select", "with", "values", "table", "show", "describe", "desc", "explain"]
    private static let serverWrites: Set = [
        "insert", "update", "delete", "merge", "replace", "create", "alter", "drop", "truncate", "grant", "revoke", "begin", "start", "commit",
        "rollback", "set", "use", "call", "do", "copy", "vacuum", "analyze", "refresh", "comment",
    ]
}

extension SQLDialect {
    var demo: DemoTraits {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        }
    }

    /// As the engine stores a value of the demo data. SQLite has no booleans, dates nor exact decimals.
    func stored(_ value: DBValue) -> DBValue {
        guard self == .sqlite else { return value }
        return switch value {
        case .bool(let flag): .int(flag ? 1 : 0)
        case .decimal(let text): Double(text).map(DBValue.double) ?? .text(text)
        case .temporal(let text), .json(let text): .text(text)
        default: value
        }
    }
}
