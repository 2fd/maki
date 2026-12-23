import DBCore

/// Reads the head of a statement word by word.
struct TokenCursor {
    private let tokens: [SQLToken]
    let dialect: SQLDialect
    private(set) var index = 0

    init(_ outline: StatementOutline, dialect: SQLDialect) { self.init(outline.tokens, dialect: dialect) }

    init(_ tokens: [SQLToken], dialect: SQLDialect) {
        self.tokens = tokens
        self.dialect = dialect
    }

    var current: SQLToken? { index < tokens.count ? tokens[index] : nil }
    var keyword: String? { current?.keyword }
    var count: Int { tokens.count - index }

    mutating func advance() { index += 1 }

    /// Skips the words if they are the next ones.
    mutating func skip(_ words: String...) -> Bool { skip(words) }

    mutating func skip(_ words: [String]) -> Bool {
        guard index + words.count <= tokens.count, words.indices.allSatisfy({ tokens[index + $0].keyword == words[$0] }) else { return false }
        index += words.count
        return true
    }

    mutating func skip(anyOf words: Set<String>) -> Bool {
        guard let keyword, words.contains(keyword) else { return false }
        index += 1
        return true
    }

    mutating func skip(symbol: String) -> Bool {
        guard current?.isSymbol(symbol) == true else { return false }
        index += 1
        return true
    }

    /// The parentheses without their content.
    mutating func skipGroup() -> Bool { skip(symbol: "(") && skip(symbol: ")") }

    /// `schema.table` as its parts; empty when there is no name here.
    mutating func name() -> [String] {
        var parts: [String] = []
        while let token = current, token.kind == .word || token.kind == .quotedIdentifier || (token.kind == .string && dialect.has(.stringsAreNames)) {
            // `U&"…"` has escapes that nobody writes in a dump. After it, Postgres accepts the character that starts them.
            let name = token.kind == .string ? token.quotedText : token.name(in: dialect)
            parts.append(name ?? token.text)
            index += 1
            if name == nil, skip("UESCAPE"), current?.kind == .string { index += 1 }
            guard skip(symbol: ".") else { break }
        }
        return parts
    }
}

/// `CREATE` `MATERIALIZED VIEW` `public.totals`: what a statement does and to what.
struct StatementSubject: Sendable, Hashable {
    /// In uppercase, and empty if the statement does not start with a word.
    var verb = ""
    /// Of object for `CREATE`, `ALTER`, `DROP` and `COMMENT ON`.
    var kind = ""
    var name: [String] = []
    /// The rest of a list, as in `DROP TABLE a, b`. For `RENAME TABLE a TO b, c TO d`, the old and the new names in turn.
    var otherNames: [[String]] = []
    var names: [[String]] { [name] + otherNames }
    /// The table of a trigger, an index, a policy or a rule.
    var owner: [String] = []
    /// `CREATE OR REPLACE`, `INSERT OR REPLACE`
    var replaces = false
    /// `CREATE … IF NOT EXISTS`
    var isConditional = false
    /// `CREATE TEMPORARY`, `DROP TEMPORARY`
    var isTemporary = false
    /// `CREATE VIRTUAL TABLE`
    private(set) var isVirtual = false
    /// How many tokens of the outline this has read.
    private(set) var length = 0

    init(_ outline: StatementOutline, dialect: SQLDialect) {
        var cursor = TokenCursor(outline, dialect: dialect)
        defer { length = cursor.index }
        guard let first = cursor.keyword else { return }
        cursor.advance()
        verb = first
        switch first {
        case "CREATE":
            skipModifiers(&cursor)
            readKind(&cursor)
            readOwner(&cursor)
        case "ALTER":
            if dialect.has(.definitionOptions) {
                _ = cursor.skip("IGNORE")
                // `ALTER ALGORITHM=MERGE DEFINER=a SQL SECURITY INVOKER VIEW v`
                skipModifiers(&cursor)
                _ = cursor.skip("IGNORE")
            }
            readKind(&cursor)
        case "DROP":
            isTemporary = cursor.skip("TEMPORARY")
            _ = cursor.skip("PROCEDURAL")
            readKind(&cursor)
            readOwner(&cursor)
            readOtherNames(&cursor)
        case "RENAME" where cursor.skip(anyOf: ["TABLE", "TABLES"]):
            kind = "TABLE"
            _ = cursor.skip("IF", "EXISTS")
            name = cursor.name()
            while cursor.current != nil {
                // MariaDB: `RENAME TABLE a WAIT 5 TO b`
                guard cursor.skip("TO") || cursor.skip(symbol: ",") else { cursor.advance(); continue }
                otherNames.append(cursor.name())
            }
        case "COMMENT":
            guard cursor.skip("ON") else { return }
            readKind(&cursor)
        case "REFRESH":
            readKind(&cursor)
        case "TRUNCATE", "ANALYZE", "LOCK":
            _ = cursor.skip(anyOf: ["TABLE", "TABLES"])
            _ = cursor.skip("ONLY")
            name = cursor.name()
            if first == "TRUNCATE" { readOtherNames(&cursor) }
        case "INSERT", "REPLACE":
            replaces = first == "REPLACE" && dialect.has(.conflictClauses)
            skipConflictClause(&cursor)
            while cursor.skip(anyOf: ["LOW_PRIORITY", "DELAYED", "HIGH_PRIORITY", "IGNORE", "INTO"]) {}
            name = cursor.name()
        case "UPDATE", "DELETE":
            skipConflictClause(&cursor)
            while cursor.skip(anyOf: ["LOW_PRIORITY", "QUICK", "IGNORE", "FROM", "ONLY"]) {}
            name = cursor.name()
        case "COPY":
            _ = cursor.skip("BINARY")
            name = cursor.name()
        case "LOAD":
            while cursor.current != nil, cursor.keyword != "TABLE" { cursor.advance() }
            cursor.advance()
            name = cursor.name()
        case "USE", "CALL":
            name = cursor.name()
        case "SELECT":
            if cursor.skip(symbol: "*") { _ = cursor.skip("FROM") }
            name = cursor.name()
            if !cursor.skipGroup() { name = [] }
        default:
            break
        }
    }

    /// `OR REPLACE`, `OR IGNORE`…
    private mutating func skipConflictClause(_ cursor: inout TokenCursor) {
        guard cursor.dialect.has(.conflictClauses), cursor.skip("OR") else { return }
        if cursor.keyword == "REPLACE" { replaces = true }
        cursor.advance()
    }

    private mutating func skipModifiers(_ cursor: inout TokenCursor) {
        while true {
            if cursor.skip("OR", "REPLACE") {
                replaces = true
            } else if cursor.skip("DEFINER") {
                _ = cursor.skip(symbol: "=")
                skipAccount(&cursor)
            } else if cursor.skip("ALGORITHM") {
                _ = cursor.skip(symbol: "=")
                cursor.advance()
            } else if cursor.skip("SQL", "SECURITY") {
                cursor.advance()
            } else if cursor.dialect.has(.definitionOptions), cursor.skip("AGGREGATE") || cursor.skip("JSON", "RELATIONAL", "DUALITY") {
                continue
            } else if cursor.dialect.has(.virtualTables), cursor.skip("VIRTUAL") {
                isVirtual = true
            } else if cursor.skip(anyOf: ["TEMPORARY", "TEMP"]) {
                isTemporary = true
            } else if !cursor.skip(anyOf: Self.modifiers) {
                return
            }
        }
    }

    /// `` `root`@`localhost` ``, `root@'%'` or `CURRENT_USER()`.
    private func skipAccount(_ cursor: inout TokenCursor) {
        cursor.advance()
        if cursor.current?.kind == .variable { return cursor.advance() }
        if cursor.skip(symbol: "@") { return cursor.advance() }
        _ = cursor.skipGroup()
    }

    private mutating func readKind(_ cursor: inout TokenCursor) {
        // `CREATE USER mapping` makes a user with that name.
        let start = cursor
        if let compound = Self.compoundKinds.first(where: { cursor.skip($0) }), compound != ["USER", "MAPPING"] || ["FOR", "IF"].contains(cursor.keyword) {
            kind = compound.joined(separator: " ")
        } else {
            cursor = start
            kind = cursor.keyword ?? ""
            cursor.advance()
        }
        _ = cursor.skip("CONCURRENTLY")
        isConditional = cursor.skip("IF", "NOT", "EXISTS")
        _ = cursor.skip("IF", "EXISTS")
        _ = cursor.skip("ONLY")
        // `ALTER SYSTEM SET x`, `CREATE INDEX ON t`
        if !["SYSTEM", "OWNED", "DEFAULT PRIVILEGES", "CAST"].contains(kind), cursor.keyword != "ON" { name = cursor.name() }
    }

    private mutating func readOwner(_ cursor: inout TokenCursor) {
        guard ["TRIGGER", "INDEX", "POLICY", "RULE"].contains(kind) else { return }
        // `CREATE RULE r AS ON INSERT TO t`
        let mark = kind == "RULE" && verb == "CREATE" ? "TO" : "ON"
        var ahead = cursor
        while ahead.current != nil, ahead.keyword != mark { ahead.advance() }
        guard ahead.skip(mark) else { return }
        _ = ahead.skip("ONLY")
        owner = ahead.name()
        cursor = ahead
    }

    private mutating func readOtherNames(_ cursor: inout TokenCursor) {
        repeat {
            // The arguments of a function, and `TRUNCATE a *`.
            _ = cursor.skipGroup() || cursor.skip(symbol: "*")
            guard cursor.skip(symbol: ",") else { return }
            _ = cursor.skip("ONLY")
            otherNames.append(cursor.name())
        } while cursor.current != nil
    }

    /// Whether the statement can have names that are not in `otherNames`.
    func hasMoreNames(in outline: StatementOutline) -> Bool { outline.isTruncated || outline.tokens.dropFirst(length).contains { $0.isSymbol(",") } }

    private static let modifiers: Set = [
        "GLOBAL", "LOCAL", "UNLOGGED", "RECURSIVE", "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR", "CONSTRAINT", "TRUSTED", "PROCEDURAL",
        "ONLINE", "OFFLINE",
    ]
    private static let compoundKinds: [[String]] = [
        "MATERIALIZED VIEW", "FOREIGN TABLE", "FOREIGN DATA WRAPPER", "USER MAPPING", "EVENT TRIGGER", "DEFAULT PRIVILEGES", "LARGE OBJECT",
        "TEXT SEARCH CONFIGURATION", "TEXT SEARCH DICTIONARY", "TEXT SEARCH PARSER", "TEXT SEARCH TEMPLATE", "OPERATOR CLASS", "OPERATOR FAMILY",
        "ACCESS METHOD", "LOGFILE GROUP", "RESOURCE GROUP", "PACKAGE BODY",
    ].map { $0.split(separator: " ").map(String.init) }

    // MARK: For people

    /// `OR REPLACE` can be only for some servers, and `TEMPORARY` cannot: they would drop another table.
    func isSame(as other: StatementSubject) -> Bool { (verb, kind, name) == (other.verb, other.kind, other.name) && isTemporary == other.isTemporary }

    /// Verb, kind and name. Never a value of the statement.
    var summary: String {
        let words = switch verb {
        case "": ["A statement"]
        case "COMMENT": ["COMMENT ON", kind]
        case "INSERT", "REPLACE": [verb, "INTO"]
        case "DELETE": [verb, "FROM"]
        default: [verb, kind]
        }
        return String((words + [name.joined(separator: ".")]).filter { !$0.isEmpty }.joined(separator: " ").prefix(200))
    }

    /// `summary`, also with whether it is about a temporary table.
    var temporarySummary: String { isTemporary ? "\(verb) TEMPORARY\(summary.dropFirst(verb.count))" : summary }

    /// `summary` for each of the names.
    func summary(of name: [String]) -> String {
        var subject = self
        subject.name = name
        return subject.summary
    }

    /// The table or view that the statement creates or fills.
    var relation: String? {
        guard !name.isEmpty else { return nil }
        let isRelation = switch verb {
        case "CREATE": ["TABLE", "VIEW", "MATERIALIZED VIEW", "FOREIGN TABLE"].contains(kind)
        case "INSERT", "REPLACE", "COPY", "LOAD": true
        default: false
        }
        return isRelation ? name.joined(separator: ".") : nil
    }
}
