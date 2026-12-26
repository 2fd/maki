import DBCore
import DBLanguage

/// Analyzes one SQL statement by its tokens. It is not a full parser: it finds every place where a statement can start and
/// requires a known one there, and in the rest looks for the clauses and functions that have effects.
///
/// Everything is one pass over the tokens without recursion, so hostile nesting cannot exhaust the stack or the clock.
struct SQLAnalyzer {
    let dialect: SQLDialect
    /// Without whitespace and comments.
    let tokens: [SQLToken]
    /// Uppercase word at each index; nil after a dot, where a keyword is a plain name (`t.into`).
    let keywords: [String?]
    /// Index of the bracket that closes or opens the one at each index.
    let partner: [Int?]
    var result = Findings()

    /// Where a query has to start: found so far and not reached yet.
    var expectedQueries: Set<Int> = []
    /// Names followed by a parenthesis that are not calls: `WITH name (a, b)`, `INSERT INTO name (a, b)`.
    var declaredNames: Set<Int> = []
    /// Set for `EXPLAIN` without `ANALYZE`, which does not run the statement.
    var isPlanOnly = false
    /// The statement writes, so clauses such as `INSERT INTO` are expected.
    var isWrite = false
    /// Of BigQuery. Only the statements with such a call need it.
    lazy var numericCalls = VectorSearch.numericCalls(in: tokens)

    init(tokens all: [SQLToken], dialect: SQLDialect) {
        self.dialect = dialect
        let tokens = all.filter { !$0.isTrivia }
        self.tokens = tokens
        keywords = tokens.indices.map { index in
            index > 0 && tokens[index - 1].isSymbol(".") ? nil : tokens[index].keyword
        }
        partner = Self.matchBrackets(tokens)
        checkTokens(all)
    }

    mutating func findings() -> Findings {
        guard !tokens.isEmpty else { return result }
        if tokens.indices.contains(where: { isBracket($0) && partner[$0] == nil }) {
            result.refuse("The parentheses do not match.", kind: .unknown)
        }
        analyzeStatement()
        return result
    }

    // MARK: Tokens

    func keyword(_ index: Int) -> String? { keywords.indices.contains(index) ? keywords[index] : nil }
    func isSymbol(_ symbol: String, _ index: Int) -> Bool { tokens.indices.contains(index) && tokens[index].isSymbol(symbol) }
    func isName(_ index: Int) -> Bool {
        tokens.indices.contains(index) && (tokens[index].kind == .word || tokens[index].kind == .quotedIdentifier)
    }
    /// The first index after the group that opens at `index`.
    func end(ofGroupAt index: Int) -> Int { max(index, partner[index] ?? tokens.count) + 1 }

    private func isBracket(_ index: Int) -> Bool { ["(", ")", "[", "]"].contains { tokens[index].isSymbol($0) } }

    private static func matchBrackets(_ tokens: [SQLToken]) -> [Int?] {
        var partner = [Int?](repeating: nil, count: tokens.count)
        var open: [Int] = []
        for (index, token) in tokens.enumerated() where token.kind == .punctuation {
            if token.isSymbol("(") || token.isSymbol("[") {
                open.append(index)
            } else if token.isSymbol(")") || token.isSymbol("]") {
                guard let start = open.last, tokens[start].isSymbol(token.isSymbol(")") ? "(" : "[") else { return partner }
                open.removeLast()
                partner[start] = index
                partner[index] = start
            }
        }
        return partner
    }

    private static let routines: Set<String> = ["FUNCTION", "PROCEDURE", "TRIGGER", "EVENT", "RULE"]

    private mutating func checkTokens(_ all: [SQLToken]) {
        if let semicolon = tokens.firstIndex(where: { $0.isSymbol(";") }) {
            // Expected in the body of a routine, and only there: a MySQL `DELIMITER` line can put several statements in one.
            let isRoutine = keyword(0) == "CREATE" && keywords[..<semicolon].contains { Self.routines.contains($0 ?? "") }
            result.refuse("There is a semicolon inside the statement.", kind: isRoutine ? .schemaChange : .unknown)
        }
        for token in all {
            switch token.defect {
            case .unterminated: result.refuse("A quote or a comment is not closed.", kind: .unknown)
            case .malformed: result.refuse("The statement contains text that the server cannot read.", kind: .unknown)
            case .ambiguous where token.kind == .string:
                result.refuse("Servers disagree on a backslash before a quote. Write that text as E'…' with doubled backslashes.", kind: .unknown)
            case .ambiguous: result.refuse("Servers read “\(printable(token.text))” in different ways.", kind: .unknown)
            case nil: break
            }
            switch token.kind {
            case .executableComment: result.refuse("MySQL runs the contents of /*! … */ comments.", kind: .unknown)
            case .quotedIdentifier where token.defect == nil && token.name(in: dialect) == nil:
                result.refuse("Names with Unicode escapes (U&\"…\") are not allowed.", kind: .unknown)
            case .blockComment where dialect.has(.hints): checkHint(token)
            default: break
            }
        }
    }

    /// The limit that the driver sets in the server when the user chooses none.
    private static let longestExecutionTime = 3_600_000

    /// Optimizer hints that change settings: `SET_VAR` and `RESOURCE_GROUP` in MySQL, `Set` in `pg_hint_plan`.
    private mutating func checkHint(_ token: SQLToken) {
        guard token.text.utf8.starts(with: "/*+".utf8) else { return }
        let names = token.text.uppercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }
        if names.contains(where: { $0 == "SET_VAR" || $0 == "RESOURCE_GROUP" || $0 == "SET" }) {
            result.refuse("Optimizer hints that change settings are not allowed.", kind: .administration)
        }
        // It replaces the limit of the session, which stops the statement when this app is not there to do it.
        for index in names.indices where names[index] == "MAX_EXECUTION_TIME" {
            let time = names.indices.contains(index + 1) ? Int(names[index + 1]) : nil
            if let time, time <= Self.longestExecutionTime { continue }
            result.refuseEffect("The MAX_EXECUTION_TIME hint takes at most \(Self.longestExecutionTime) milliseconds, which is one hour.", kind: .read)
        }
    }

    // MARK: Statement

    private mutating func analyzeStatement() {
        switch keyword(0) {
        case "EXPLAIN": analyzeExplain()
        case "DESCRIBE" where dialect.has(.describe), "DESC" where dialect.has(.describe): analyzeExplain()
        case "SHOW": analyzeShow()
        case "SELECT", "WITH": scanQuery(from: 0)
        case "VALUES" where dialect.has(.valuesStatement), "TABLE" where dialect.has(.tableStatement), "FROM" where dialect.has(.pipes): scanQuery(from: 0)
        case "PRAGMA" where dialect.has(.pragmas): analyzePragma()
        case let head?: analyzeOther(head)
        case nil where isSymbol("(", 0): scanQuery(from: 0)
        case nil: result.refuse("The statement does not start with a known word.", kind: .unknown)
        }
    }

    mutating func scanQuery(from start: Int) {
        expectedQueries.insert(start)
        guard start < tokens.count else { return result.refuse("The statement is incomplete.", kind: .unknown) }
        scan(from: start)
    }

    private mutating func analyzeOther(_ head: String) {
        if Self.dataHeads.contains(head) {
            recordChange(head, at: 0)
            scan(from: 0)
            return
        }
        guard var effect = StatementHeads.effect(of: head, dialect: dialect) else {
            return result.refuseEffect("“\(printable(head))” is not a statement this app recognizes.", kind: .unknown)
        }
        effect.refine(head: head, words: keywords, dialect: dialect)
        if effect.action == .update, ["CREATE", "ALTER"].contains(head), queryMayDelete() { effect.action = .delete }
        result.refuseEffect(effect.message, kind: effect.kind, action: effect.action, isDestructive: effect.isDestructive)
    }

    /// The query of `CREATE TABLE … AS SELECT` runs, and the one of a view will. Nothing else of the statement is looked at, because the types of the
    /// columns look like functions.
    private func queryMayDelete() -> Bool {
        guard let start = keywords.firstIndex(where: { $0 == "SELECT" }) else { return false }
        var query = self
        query.result = Findings()
        query.scan(from: start)
        return query.result.hidesEffects || query.result.action == .delete
    }

    // MARK: EXPLAIN, DESCRIBE and SHOW

    private static let explainOptions = words("""
        ANALYZE ANALYSE VERBOSE COSTS SETTINGS GENERIC_PLAN BUFFERS SERIALIZE WAL TIMING SUMMARY MEMORY FORMAT IO DIST DISTSQL OPT TYPES VEC PLAN
        """)

    private mutating func analyzeExplain() {
        var index = 1
        let options: ExplainOptions
        switch dialect {
        case .postgres: options = postgresExplainOptions(&index)
        case .mysql: options = mysqlExplainOptions(&index)
        case .sqlite:
            skipSQLiteExplain(&index)
            options = .read(runs: false, isAny: index > 1)
        case .bigquery: return result.refuse("BigQuery has no EXPLAIN statement.", kind: .unknown)
        }
        let isAnalyzed: Bool, hasOptions: Bool
        switch options {
        case .unknown: return result.refuse("EXPLAIN has an unknown option.", kind: .unknown)
        case .forConnection: return
        case .read(let runs, let isAny): (isAnalyzed, hasOptions) = (runs, isAny)
        }
        switch keyword(index) {
        case "SELECT", "WITH", "VALUES": break
        case "TABLE" where dialect.has(.tableStatement): break
        case let head? where Self.dataHeads.contains(head): break
        case nil where isSymbol("(", index): break
        default:
            if dialect.has(.describe), !hasOptions, isTableDescription(from: index) { return }
            return result.refuse("EXPLAIN is only allowed for a query.", kind: .unknown)
        }
        isPlanOnly = !isAnalyzed
        if isAnalyzed { result.warn(.info, "EXPLAIN ANALYZE runs the statement.") }
        scanQuery(from: index)
    }

    private enum ExplainOptions {
        /// `runs`: the statement is not only planned.
        case read(runs: Bool, isAny: Bool)
        /// What another session does. There is no statement.
        case forConnection
        case unknown
    }

    private func postgresExplainOptions(_ index: inout Int) -> ExplainOptions {
        let start = index
        var isAnalyzed = false
        words: while let word = keyword(index) {
            switch word {
            case "ANALYZE", "ANALYSE": isAnalyzed = true
            case "VERBOSE": break
            default: break words
            }
            index += 1
        }
        let hasWords = index > start
        guard isSymbol("(", index), let first = keyword(index + 1), Self.explainOptions.contains(first) else { return .read(runs: isAnalyzed, isAny: hasWords) }
        let close = end(ofGroupAt: index)
        for option in index + 1..<max(index + 1, close - 1) where isSymbol("(", option - 1) || isSymbol(",", option - 1) {
            guard let name = keyword(option), Self.explainOptions.contains(name) else { return .unknown }
            if name == "ANALYZE" || name == "ANALYSE" { isAnalyzed = true }
        }
        index = close
        return .read(runs: isAnalyzed, isAny: true)
    }

    private func mysqlExplainOptions(_ index: inout Int) -> ExplainOptions {
        let start = index
        var isAnalyzed = false
        words: while let word = keyword(index) {
            switch word {
            case "ANALYZE":
                isAnalyzed = true
                index += 1
            case "EXTENDED" where index + 1 < tokens.count, "PARTITIONS" where index + 1 < tokens.count: index += 1
            case "FORMAT" where isSymbol("=", index + 1): index += 3
            case "FOR" where keyword(index + 1) == "CONNECTION" && tokens.count == index + 3: return .forConnection
            case "FOR" where keyword(index + 1) == "SCHEMA" || keyword(index + 1) == "DATABASE": index += 3
            default: break words
            }
        }
        return .read(runs: isAnalyzed, isAny: index > start)
    }

    /// `DESCRIBE [schema.]table [column | 'pattern']`
    private func isTableDescription(from start: Int) -> Bool {
        guard isName(start), !keywords.contains("INTO") else { return false }
        var index = start + 1
        if isSymbol(".", index), isName(index + 1) { index += 2 }
        if isName(index) || (index < tokens.count && tokens[index].kind == .string) { index += 1 }
        return index == tokens.count
    }

    /// First words of the `SHOW` statements that only read. CockroachDB's `SHOW COMMIT TIMESTAMP` commits, and `SHOW BACKUP`
    /// and `SHOW TRACE` reach outside of the database.
    private static let postgresShow = words("""
        ALL COLUMNS CONSTRAINT CONSTRAINTS CREATE DATABASE DATABASES ENUMS FUNCTIONS GRANTS INDEX INDEXES KEYS LOCALITY PARTITIONS PROCEDURE
        PROCEDURES QUERIES RANGES REGIONS ROLES SCHEMAS SEQUENCES SESSION SESSIONS STATEMENTS STATISTICS TABLES TIME TRANSACTION TRIGGERS TYPES
        USERS VIEW ZONE
        """)
    private static let mysqlShow = words("""
        ALL ANALYZE AUTHORS BINARY BINDINGS BINLOG CHARACTER CHARSET COLLATION COLUMNS CONTRIBUTORS COUNT CREATE DATABASES ENGINE ENGINES ERRORS
        EVENTS EXPLAIN EXTENDED FIELDS FULL FUNCTION GLOBAL GRANTS INDEX INDEXES KEYS KEYSPACES LOCAL MASTER OPEN PACKAGE PLACEMENT PLUGINS
        PRIVILEGES PROCEDURE PROCESSLIST PROFILE PROFILES RELAYLOG REPLICA REPLICAS SCHEMAS SESSION SLAVE STATS_BUCKETS STATS_HEALTHY
        STATS_HISTOGRAMS STATS_META STATUS STORAGE TABLE TABLES TRIGGERS VARIABLES VITESS_SHARDS VITESS_TABLETS VSCHEMA WARNINGS
        """)

    private mutating func analyzeShow() {
        switch dialect {
        case .postgres:
            let rest = tokens.indices.dropFirst()
            let isSetting = tokens.count >= 2 && tokens.count.isMultiple(of: 2) && rest.allSatisfy {
                $0.isMultiple(of: 2) ? isSymbol(".", $0) : isName($0)
            }
            let isPlain = rest.allSatisfy { isName($0) || isSymbol(".", $0) || isSymbol(",", $0) || isSymbol("=", $0) || tokens[$0].kind == .string }
            guard isSetting || (isPlain && keyword(1).map(Self.postgresShow.contains) == true) else {
                return result.refuse("This SHOW statement is not known to be read-only.", kind: .unknown)
            }
        case .mysql:
            guard let what = keyword(1), Self.mysqlShow.contains(what) else {
                return result.refuse("This SHOW statement is not known to be read-only.", kind: .unknown)
            }
            // Its WHERE accepts any expression.
            scan(from: 2, isShow: true)
        case .sqlite, .bigquery: result.refuse("\(dialect.engine.displayName) has no SHOW statement.", kind: .unknown)
        }
    }
}
