import DBCore

/// Finds out whether a semicolon belongs to the body of a `CREATE` statement: `BEGIN … END` in routines, and the parentheses of
/// `CREATE RULE … DO (a; b)`.
///
/// Postgres runs every statement of a text, so there it has to be what its grammar says, or a statement could hide in the body of another
/// one. `BEGIN` can be the name of anything, and only `BEGIN ATOMIC` opens a body. `CASE` and `END` can be the name of a column, but an
/// `END` that starts a statement of the body can only close it: no expression has a semicolon. The body of a trigger of SQLite ends in the
/// same way. MySQL runs only one statement per request, and there it is the same heuristic as in `psql`.
///
/// BigQuery also has blocks outside of `CREATE`: see `GoogleSQLBlocks`.
struct RoutineBody {
    private let dialect: SQLDialect
    private var words: [String] = []
    /// Of object: what follows `CREATE` or `CREATE OR REPLACE`.
    private var kind = ""
    private var isRoutine = false
    private var parentheses = 0
    private var blocks = 0
    private var isAfterDot = false
    private var isAfterEnd = false
    /// Postgres: the last token is a `BEGIN` that can open the body.
    private var isAfterBegin = false
    /// Postgres and SQLite: the next token is the first one of a statement of the body.
    private var isAtStart = false
    /// BigQuery, which has nothing to do with the rest.
    private var script: GoogleSQLBlocks?

    init(dialect: SQLDialect) {
        self.dialect = dialect
        script = dialect.has(.scriptBlocks) ? GoogleSQLBlocks() : nil
    }

    var isOpen: Bool { script?.isOpen ?? (blocks > 0 || (parentheses > 0 && kind == "RULE")) }

    /// Whether the next word can make a difference. Otherwise it is the same as any other token.
    var needsWord: Bool { words.count < 4 || words.first == "CREATE" }

    /// - Parameter word: In ASCII uppercase.
    mutating func observe(word: String) {
        script?.observe(word: word)
        guard script == nil else { return }
        defer { isAfterDot = false }
        if isAfterDot { return }
        // `EXPLAIN QUERY PLAN CREATE TRIGGER …`
        if words.isEmpty, dialect.has(.triggerBodies), ["EXPLAIN", "QUERY", "PLAN"].contains(word) { return }
        if words.count < 4 {
            words.append(word)
            if words.count == (words.starts(with: ["CREATE", "OR", "REPLACE"]) ? 4 : 2), words[0] == "CREATE", word != "OR" { kind = word }
        }
        guard words.first == "CREATE" else { return }
        switch dialect {
        case .postgres: observePostgres(word)
        case .mysql: observeMySQL(word)
        case .sqlite: observeSQLite(word)
        case .bigquery: break
        }
    }

    /// `CREATE [TEMP] TRIGGER … BEGIN …; …; END`. A trigger can be called `begin`, and that does no harm: there is no semicolon before the
    /// body, and an `END` that comes first in a statement can only be the one of the body.
    private mutating func observeSQLite(_ word: String) {
        let wasAtStart = isAtStart
        isAtStart = false
        if kind == "TEMP" || kind == "TEMPORARY", words.count == 3, word == "TRIGGER" { kind = word }
        guard kind == "TRIGGER" else { return }
        if blocks > 0 {
            if wasAtStart, word == "END" { blocks = 0 }
        } else if word == "BEGIN" {
            (blocks, isAtStart) = (1, true)
        }
    }

    private mutating func observePostgres(_ word: String) {
        let (wasAfterBegin, wasAtStart) = (isAfterBegin, isAtStart)
        (isAfterBegin, isAtStart) = (false, false)
        if blocks > 0 {
            if wasAtStart, word == "END" { blocks = 0 }
        } else if parentheses == 0, kind == "FUNCTION" || kind == "PROCEDURE" {
            isAfterBegin = word == "BEGIN"
            if wasAfterBegin, word == "ATOMIC" { (blocks, isAtStart) = (1, true) }
        }
    }

    private mutating func observeMySQL(_ word: String) {
        if isAfterEnd {
            isAfterEnd = false
            switch word {
            case "IF", "LOOP", "REPEAT", "WHILE", "FOR": return
            case "CASE": return closeBlock()
            default: closeBlock()
            }
        }
        switch word {
        case "FUNCTION", "PROCEDURE", "TRIGGER", "EVENT": isRoutine = true
        // Inside parentheses it is the name of a parameter.
        case "BEGIN" where isRoutine && (parentheses == 0 || blocks > 0): blocks += 1
        case "CASE" where blocks > 0: blocks += 1
        case "END" where blocks > 0: isAfterEnd = true
        default: break
        }
    }

    mutating func observe(symbol: UInt16) {
        script?.observe(symbol: symbol)
        guard script == nil else { return }
        observeOther()
        switch symbol {
        case .openParen: parentheses += 1
        case .closeParen: parentheses = max(0, parentheses - 1)
        case .dot: isAfterDot = true
        case .semicolon: isAtStart = blocks > 0
        default: break
        }
    }

    mutating func observeOther() {
        script?.observeOther()
        (isAfterDot, isAfterBegin, isAtStart) = (false, false, false)
        if isAfterEnd {
            isAfterEnd = false
            closeBlock()
        }
    }

    private mutating func closeBlock() { blocks = max(0, blocks - 1) }
}
