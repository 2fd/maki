import DBCore
import DBLanguage

/// Functions called as attributes. PostgreSQL reads `(pid).pg_terminate_backend` as `pg_terminate_backend(pid)`. The value can also be
/// the row of a function in `FROM` that returns one value: `SELECT s.pg_sleep FROM generate_series(5, 5) s`.
extension SQLAnalyzer {
    mutating func checkAttributes(from start: Int) {
        guard dialect.has(.attributeCalls) else { return }
        let rows = RowNames(in: self, from: start)
        // Names that belong to a value, so that the whole of `(a).b.c` does.
        var attributes: Set<Int> = []
        for index in tokens.indices.dropFirst(max(start, 2)) where isName(index) && isSymbol(".", index - 1) {
            let owner = index - 2
            let isOfValue = isSymbol(")", owner) || isSymbol("]", owner) || tokens[owner].kind == .parameter || attributes.contains(owner)
            if isOfValue { attributes.insert(index) }
            guard !isSymbol("(", index + 1), let name = tokens[index].name(in: dialect) else { continue }
            let catalog = dialect.functions
            if let effect = catalog.effect(of: name.lowercasedASCII, schema: nil) {
                if !isOfValue, let row = tokens[owner].name(in: dialect), rows.isColumn(name, of: row) || (isWrite && Self.rowsOfWrites.contains(row)) { continue }
                let message = "“.\(printable(name))” can call a function that \(effect.message)"
                result.refuse(isOfValue ? message : "\(message) If it is a column, write it without the name of its table.", kind: effect.kind, action: effect.action)
                result.warn(.caution, message)
            } else if isOfValue, !catalog.safe.contains(name) {
                result.noteAttribute(name)
            }
        }
    }

    /// Rows that a write has without a `FROM`: `ON CONFLICT … SET n = excluded.n RETURNING old.n`.
    private static let rowsOfWrites: Set<String> = ["excluded", "old", "new"]
}

/// What the name before a dot can stand for: `t` in `t.id`.
///
/// Only a row that surely has the column counts as one, so what this does not understand is refused. The names do not say in which
/// subquery they are, so a name with several meanings has all of them.
private struct RowNames {
    /// Tables, views, subqueries and everything else that has rows. PostgreSQL does not call a function on these.
    private var relations: Set<String> = []
    /// Functions, whose row can be a plain value, with the columns that it surely has.
    private var functions: [String: Set<String>] = [:]
    /// There is a function whose row has a name that only the server knows.
    private var hasUnknownName = false

    /// PostgreSQL cuts longer names, so two different ones can be the same.
    private static let longestName = 63

    func isColumn(_ name: String, of row: String) -> Bool {
        guard !hasUnknownName, row.utf8.count <= Self.longestName else { return false }
        // A column of the row comes before a function with the same name.
        if let columns = functions[Self.key(row)] { return columns.contains(name) }
        return relations.contains(Self.key(row))
    }

    /// Some servers ignore the case of letters outside ASCII.
    private static func key(_ name: String) -> String { String(decoding: name.utf8.prefix(longestName), as: UTF8.self).lowercased() }

    // MARK: Reading FROM

    /// What the scan knows of the statement or of the group in brackets where it is.
    private struct Level {
        /// It can have a `FROM`: `(SELECT …)`, but not `extract(year FROM d)`.
        let isQuery: Bool
        /// It is in the place of a table: `FROM (a CROSS JOIN b)`.
        let isItem: Bool
        /// After `FROM`, where a comma comes before another table.
        var isInFrom = false
    }

    /// Reserved words, so none of them can be an alias that ends the list too soon.
    private static let endsOfFrom: Set<String> = [
        "SELECT", "WHERE", "HAVING", "WINDOW", "LIMIT", "OFFSET", "FETCH", "UNION", "EXCEPT", "INTERSECT", "RETURNING",
    ]
    private static let queryHeads: Set<String> = SQLAnalyzer.dataHeads.union(["SELECT", "WITH", "VALUES", "TABLE"])

    init(in statement: SQLAnalyzer, from start: Int) {
        var levels = [Level(isQuery: true, isItem: false)]
        for index in statement.tokens.indices.dropFirst(start) {
            guard var level = levels.last else { return }
            let isItem = Self.isItem(index, in: statement, level: level)
            if isItem { readItem(at: index, in: statement) }
            if statement.isSymbol("(", index) || statement.isSymbol("[", index) {
                let isQuery = statement.isSymbol("(", index + 1) || statement.keyword(index + 1).map(Self.queryHeads.contains) == true
                levels.append(Level(isQuery: isQuery, isItem: isItem))
                continue
            }
            if statement.isSymbol(")", index) || statement.isSymbol("]", index) {
                if levels.count > 1 { levels.removeLast() }
                continue
            }
            switch statement.keyword(index) {
            case "FROM" where Self.startsList(index, in: statement, level: level), "USING": level.isInFrom = true
            case "GROUP" where statement.keyword(index + 1) == "BY", "ORDER" where statement.keyword(index + 1) == "BY": level.isInFrom = false
            case let word? where Self.endsOfFrom.contains(word): level.isInFrom = false
            default: continue
            }
            levels[levels.count - 1] = level
        }
    }

    /// A table, or something in its place, starts at `index`.
    private static func isItem(_ index: Int, in statement: SQLAnalyzer, level: Level) -> Bool {
        if statement.isSymbol(",", index - 1) { return level.isInFrom }
        if statement.isSymbol("(", index - 1) { return level.isItem }
        switch statement.keyword(index - 1) {
        case "FROM": return startsList(index - 1, in: statement, level: level)
        case "JOIN", "LATERAL", "ONLY", "USING", "UPDATE", "INTO", "TABLE": return true
        default: return false
        }
    }

    /// The `FROM` of a query, and the one of `ROWS FROM (…)`, but not `a IS NOT DISTINCT FROM b`.
    private static func startsList(_ from: Int, in statement: SQLAnalyzer, level: Level) -> Bool {
        if statement.keyword(from - 1) == "DISTINCT", ["IS", "NOT"].contains(statement.keyword(from - 2)) { return false }
        return level.isQuery || statement.keyword(from - 1) == "ROWS"
    }

    private mutating func readItem(at start: Int, in statement: SQLAnalyzer) {
        if statement.isSymbol("(", start) {
            let end = statement.end(ofGroupAt: start)
            // `ROWS FROM (f(…)) name`
            if statement.keyword(start - 1) == "FROM", statement.keyword(start - 2) == "ROWS" {
                addFunction(at: Self.alias(at: end, in: statement), in: statement)
            } else {
                addRelation(at: Self.alias(at: end, in: statement), in: statement)
            }
            return
        }
        guard statement.isName(start) else { return }
        // What follows these is the item.
        if ["LATERAL", "ONLY", "SELECT"].contains(statement.keyword(start)) || (statement.keyword(start) == "ROWS" && statement.keyword(start + 1) == "FROM") { return }
        var name = start
        while statement.isSymbol(".", name + 1), statement.isName(name + 2) { name += 2 }
        let word = statement.keyword(name)
        let open = word == "COLLATION" && statement.keyword(name + 1) == "FOR" ? name + 2 : name + 1
        let isCall = statement.isSymbol("(", open) && !statement.declaredNames.contains(name)
        let alias = Self.alias(at: isCall ? statement.end(ofGroupAt: open) : name + 1, in: statement)
        if word == "JSON_TABLE" || word == "XMLTABLE" {
            addRelation(at: alias, in: statement)
        } else if isCall || word.map(Self.valueFunctions.contains) == true {
            // Without an alias, the row has the name of the function. Both count, because any word after it looks like an alias.
            addFunction(at: name, columns: [], in: statement)
            addFunction(at: alias, in: statement)
            let isUnnamed = open > name + 1 || word.map { Self.valueFunctions.contains($0) || Self.renamedFunctions.contains($0) } == true
            if isUnnamed, alias.map({ statement.keyword($0 - 1) == "AS" }) != true { hasUnknownName = true }
        } else {
            addRelation(at: name, in: statement)
            addRelation(at: alias, in: statement)
        }
    }

    private static func alias(at end: Int, in statement: SQLAnalyzer) -> Int? {
        var index = end
        if statement.keyword(index) == "WITH", statement.keyword(index + 1) == "ORDINALITY" { index += 2 }
        // `t@index` in CockroachDB, and `t *`.
        if statement.isSymbol("@", index) { index += 2 }
        if statement.isSymbol("*", index) { index += 1 }
        if statement.keyword(index) == "AS" { index += 1 }
        return statement.isName(index) ? index : nil
    }

    private mutating func addRelation(at index: Int?, in statement: SQLAnalyzer) {
        if let index, let name = statement.tokens[index].name(in: statement.dialect) { relations.insert(Self.key(name)) }
    }

    private mutating func addFunction(at index: Int?, columns declared: Set<String>? = nil, in statement: SQLAnalyzer) {
        guard let index, let name = statement.tokens[index].name(in: statement.dialect) else { return }
        let columns = declared ?? Self.columns(at: index + 1, in: statement)
        // The same alias can appear in several subqueries.
        functions[Self.key(name)] = functions[Self.key(name)]?.intersection(columns) ?? columns
    }

    /// The names in `(a, b)` or `(a int, b text)`.
    private static func columns(at open: Int, in statement: SQLAnalyzer) -> Set<String> {
        guard statement.isSymbol("(", open), let close = statement.partner[open] else { return [] }
        var columns: Set<String> = []
        var index = open + 1
        while index < close {
            let startsColumn = statement.isSymbol("(", index - 1) || statement.isSymbol(",", index - 1)
            if startsColumn, let name = statement.tokens[index].name(in: statement.dialect) { columns.insert(name) }
            index = statement.isSymbol("(", index) || statement.isSymbol("[", index) ? statement.end(ofGroupAt: index) : index + 1
        }
        return columns
    }

    /// Functions without parentheses. Old servers replace them with others, which give other names to the row.
    private static let valueFunctions = words("""
        CURRENT_CATALOG CURRENT_DATE CURRENT_ROLE CURRENT_SCHEMA CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER LOCALTIME LOCALTIMESTAMP SESSION_USER
        SYSTEM_USER USER
        """)
    /// Syntax that PostgreSQL turns into something with another name: `CAST(pid AS int)` is `pid`, `CAST('a' AS text)` is `text`, and
    /// `TRIM('a')` is `btrim`.
    private static let renamedFunctions = words("CAST TREAT TRIM EXTRACT")
}
