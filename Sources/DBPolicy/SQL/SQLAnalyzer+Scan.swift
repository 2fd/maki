import DBCore
import DBLanguage

extension SQLAnalyzer {
    /// Statements that change rows. In PostgreSQL they can also be the body of a CTE.
    static let dataHeads: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "UPSERT"]
    private static let changeHeads: Set<String> = dataHeads.union([
        "TRUNCATE", "DROP", "CREATE", "ALTER", "GRANT", "REVOKE", "CALL", "EXECUTE", "COPY",
    ])

    /// Looks at every token once. Heads of queries are checked where one is expected; `(`, `[` and `UNION` must not start
    /// anything else.
    mutating func scan(from start: Int, isShow: Bool = false) {
        var enclosing: [Int] = []
        for index in tokens.indices.dropFirst(start) {
            if expectedQueries.contains(index) { checkQueryHead(at: index) }
            checkFunction(at: index)
            if let word = keyword(index) {
                checkClause(word, at: index, isShow: isShow)
            } else if isSymbol("(", index) {
                checkGroup(at: index)
                enclosing.append(index)
            } else if isSymbol("[", index) {
                checkBracket(at: index, isInsideArray: enclosing.last.map { isSymbol("[", $0) } ?? false)
                enclosing.append(index)
            } else if isSymbol(")", index) || isSymbol("]", index) {
                _ = enclosing.popLast()
            } else if isSymbol(":=", index), dialect.has(.assignments) {
                checkAssignment(at: index)
            } else if isSymbol("|>", index), dialect.has(.pipes) {
                checkPipe(at: index)
            }
        }
        checkAttributes(from: start)
        if dialect.has(.pragmas) { checkSQLiteTables(from: start) }
    }

    /// `@n := @n + 1` numbers rows in MySQL 5.7. The variable is not data and ends with the session, so it is allowed.
    private mutating func checkAssignment(at index: Int) {
        guard index > 0, tokens[index - 1].kind == .variable, !tokens[index - 1].text.hasPrefix("@@") else {
            return result.refuseEffect("Assigns something other than a user variable with “:=”.", kind: .administration)
        }
        result.warn(.info, "Assigns user variables, which last until the session ends.")
    }

    // MARK: Statement positions

    private mutating func checkQueryHead(at index: Int) {
        switch keyword(index) {
        case "SELECT": break
        case "TABLE" where dialect.has(.tableStatement), "FROM" where dialect.has(.pipes): break
        // PostgreSQL does not reserve this word, so it can also be the name of a column: `… SET values DELETE FROM t`.
        case "VALUES" where dialect.has(.valuesStatement) && isSymbol("(", index + 1), "VALUES" where dialect.has(.valuesRow) && keyword(index + 1) == "ROW": break
        case "WITH": readCommonTables(at: index)
        case nil where isSymbol("(", index): expectedQueries.insert(index + 1)
        case let head? where Self.dataHeads.contains(head): recordChange(head, at: index)
        default: result.refuse("There is something other than a query where a query must start.", kind: .unknown)
        }
    }

    private mutating func checkGroup(at index: Int) {
        guard !expectedQueries.contains(index + 1) else { return }
        if keyword(index + 1) == "WITH", !isWithExpression(index + 1) {
            expectedQueries.insert(index + 1)
        } else {
            checkStatementStart(at: index + 1)
        }
    }

    /// Refuses a statement in a position where only queries and expressions belong. `(REPLACE(a, 'b', 'c'))` and `(update)` are
    /// a function and a column.
    private mutating func checkStatementStart(at index: Int) {
        guard let word = keyword(index), Self.changeHeads.contains(word), isName(index + 1) else { return }
        if let next = keyword(index + 1), ["IS", "IN", "AND", "OR", "NOT", "LIKE", "ILIKE", "ORDER"].contains(next) { return }
        if Self.dataHeads.contains(word) {
            recordChange(word, at: index)
        } else {
            result.refuseEffect("\(word) inside another statement.", kind: .unknown)
        }
    }

    /// `WITH(a AS 1, a + 1)`
    private func isWithExpression(_ index: Int) -> Bool { dialect.has(.withExpressions) && isSymbol("(", index + 1) }

    /// CockroachDB runs any statement between brackets as a table: `SELECT * FROM [DELETE FROM t RETURNING *]`. In the legacy SQL of BigQuery
    /// they are around the name of one.
    private mutating func checkBracket(at index: Int, isInsideArray: Bool) {
        let previous = index - 1
        if dialect.has(.arrayLiterals) {
            if ["FROM", "JOIN"].contains(keyword(previous)) { result.refuse("Brackets can only be used for arrays.", kind: .unknown) }
            return checkStatementStart(at: index + 1)
        }
        let isSubscript = isSymbol(")", previous) || isSymbol("]", previous) || tokens[max(0, previous)].kind == .parameter
            || (isName(previous) && !["FROM", "JOIN", "LATERAL", "ONLY", "USING", "SELECT", "WHERE"].contains(keyword(previous)))
        // Inside an array, `[` starts a nested one: `ARRAY[[1, 2], [3, 4]]`.
        let isNested = isInsideArray && (isSymbol("[", previous) || isSymbol(",", previous))
        if !isSubscript, !isNested {
            result.refuse("Brackets can only be used for arrays.", kind: .unknown)
        }
        checkStatementStart(at: index + 1)
    }

    // MARK: Clauses with effects

    private static let insertWords: Set<String> = dataHeads.union(["IGNORE", "DELAYED", "LOW_PRIORITY", "HIGH_PRIORITY"])
    /// What follows a `WITH` that does not start a list of common tables.
    private static let withClauses: Set<String> = [
        "ORDINALITY", "TIME", "TIES", "ROLLUP", "QUERY", "UNIQUE", "WRAPPER", "CONDITIONAL", "UNCONDITIONAL", "ARRAY",
    ]
    private static let googleWithClauses: Set<String> = ["OFFSET", "DEPTH", "DIFFERENTIAL_PRIVACY", "AGGREGATION_THRESHOLD"]

    private func startsNoTables(_ with: Int) -> Bool {
        guard let next = keyword(with + 1) else { return isWithExpression(with) }
        return (dialect.has(.withExpressions) ? Self.googleWithClauses : Self.withClauses).contains(next)
    }

    private mutating func checkClause(_ word: String, at index: Int, isShow: Bool) {
        let next = keyword(index + 1)
        switch word {
        case "INTO":
            // `SELECT insert INTO t` selects a column: it is only an INSERT when one was found before.
            if isWrite, let previous = keyword(index - 1), Self.insertWords.contains(previous) { return }
            switch dialect {
            case .postgres: result.refuseEffect("SELECT INTO creates a table.", kind: .schemaChange, action: .update)
            case .mysql where next == "OUTFILE" || next == "DUMPFILE":
                result.refuseEffect("INTO \(next ?? "") writes a file on the server.", kind: .administration)
            case .mysql: result.refuseEffect("INTO stores the result.", kind: .write, action: .update)
            case .sqlite, .bigquery: result.refuse("INTO is not allowed in a query.", kind: .unknown)
            }
        case "FOR" where next == "UPDATE" || next == "SHARE" || next == "NO" || next == "KEY":
            result.refuseEffect("FOR \(next ?? "") locks the rows it reads.", kind: .write, action: .update)
        case "LOCK" where dialect.has(.lockInShareMode) && next == "IN":
            result.refuseEffect("LOCK IN SHARE MODE locks the rows it reads.", kind: .write, action: .update)
        case "PROCEDURE" where dialect.has(.procedureClause) && !isShow:
            result.refuse("PROCEDURE is not allowed in a query.", kind: .unknown)
        case "NEXT" where dialect.has(.nextValue) && keyword(index - 1) != "FETCH":
            // `NEXT VALUE FOR s` in MariaDB and TiDB, `NEXT 5 VALUES` in Vitess.
            let following = tokens.indices.contains(index + 1) ? tokens[index + 1].kind : nil
            if next == "VALUE" || next == "VALUES" || following == .number || following == .parameter {
                result.refuseEffect("NEXT VALUE advances a sequence.", kind: .write, action: .update)
            }
        case "UNION", "EXCEPT", "INTERSECT":
            checkStatementStart(at: next == "ALL" || next == "DISTINCT" ? index + 2 : index + 1)
        case "WITH" where !expectedQueries.contains(index) && !startsNoTables(index) && !(dialect.has(.pipes) && isSymbol("|>", index - 1)):
            // `INSERT INTO t WITH … SELECT …`
            guard isWrite else { return result.refuse("There is a WITH clause in an unexpected place.", kind: .unknown) }
            readCommonTables(at: index)
        default: break
        }
    }

    /// The parenthesis after `INSERT INTO schema.name` has columns.
    private mutating func markInsertTarget(from start: Int) {
        var index = start
        while let word = keyword(index), word == "INTO" || Self.insertWords.contains(word) { index += 1 }
        while isName(index), isSymbol(".", index + 1) { index += 2 }
        if isName(index) { declaredNames.insert(index) }
    }

    // MARK: Changes to rows

    mutating func recordChange(_ head: String, at index: Int) {
        isWrite = true
        if isPlanOnly { return result.refuse("EXPLAIN is only allowed for a read-only query.") }
        switch head {
        case "UPDATE", "DELETE":
            let verb = head == "UPDATE" ? "Updates" : "Deletes"
            switch SQLCondition(after: index, in: self) {
            case .missing: result.refuseEffect("\(verb) every row: there is no WHERE.", kind: .write, isDestructive: true)
            case .alwaysTrue: result.refuseEffect("\(verb) every row: the WHERE is always true.", kind: .write, isDestructive: true)
            case .present: result.refuseEffect("\(verb) rows.", kind: .write, action: head == "DELETE" || replacesRows(at: index) ? .delete : .update)
            }
        case "MERGE":
            let deletes = keywords[index...].contains("DELETE")
            result.refuseEffect(deletes ? "Inserts, updates or deletes rows." : "Inserts or updates rows.", kind: .write, action: deletes ? .delete : .update)
        case "REPLACE", "UPSERT":
            markInsertTarget(from: index + 1)
            result.refuseEffect("Inserts rows and replaces the existing ones.", kind: .write, action: head == "UPSERT" ? .update : .delete)
        default:
            markInsertTarget(from: index + 1)
            result.refuseEffect("Inserts rows.", kind: .write, action: replacesRows(at: index) ? .delete : .update)
        }
    }

    /// `INSERT OR REPLACE` and `UPDATE OR REPLACE` in SQLite delete the rows that are in the way, and what depends on them, as `REPLACE` does.
    private func replacesRows(at index: Int) -> Bool { dialect == .sqlite && keyword(index + 1) == "OR" && keyword(index + 2) == "REPLACE" }
}

/// The `WHERE` of an `UPDATE` or `DELETE`, ignoring the ones that belong to its subqueries.
private enum SQLCondition {
    case missing, alwaysTrue, present

    init(after head: Int, in statement: SQLAnalyzer) {
        let level = Self.level(from: head + 1, in: statement)
        guard let position = level.firstIndex(where: { statement.keyword($0) == "WHERE" }) else {
            self = .missing
            return
        }
        let end: Set<String> = ["RETURNING", "ORDER", "LIMIT"]
        let condition = level[(position + 1)...].prefix { !end.contains(statement.keyword($0) ?? "") && !statement.isSymbol(";", $0) }
        let alternatives = condition.split { statement.keyword($0) == "OR" || (statement.dialect.has(.pipesAreOr) && statement.isSymbol("||", $0)) }
        self = alternatives.contains { Self.isAlwaysTrue($0, in: statement) } ? .alwaysTrue : .present
    }

    /// Indexes at the depth of `start` up to the end of the statement; of each group in brackets, only the opening one.
    private static func level(from start: Int, in statement: SQLAnalyzer) -> [Int] {
        var indexes: [Int] = []
        var index = start
        while index < statement.tokens.count, !statement.isSymbol(")", index), !statement.isSymbol("]", index) {
            // Nothing after these belongs to the change. Stopping also keeps the analysis linear for text that repeats them.
            if let word = statement.keyword(index), ["UNION", "EXCEPT", "INTERSECT"].contains(word) { break }
            indexes.append(index)
            let isGroup = statement.isSymbol("(", index) || statement.isSymbol("[", index)
            index = isGroup ? statement.end(ofGroupAt: index) : index + 1
        }
        return indexes
    }

    /// `true`, `1`, `1 = 1`, `id = id`, with or without parentheses. It catches slips and lazy tricks, not every tautology.
    private static func isAlwaysTrue(_ condition: ArraySlice<Int>, in statement: SQLAnalyzer) -> Bool {
        guard let first = condition.first, let last = condition.last, condition.count <= 3 else { return false }
        var range = condition.count == 1 && statement.isSymbol("(", first) ? first...max(first, statement.partner[first] ?? first) : first...last
        while range.count > 2, statement.isSymbol("(", range.lowerBound), statement.partner[range.lowerBound] == range.upperBound {
            range = range.lowerBound + 1...range.upperBound - 1
        }
        guard range.count <= 3 else { return false }
        let parts = Array(statement.tokens[range])
        switch parts.count {
        case 1: return parts[0].keyword == "TRUE" || (parts[0].kind == .number && !parts[0].text.allSatisfy { $0 == "0" || $0 == "." })
        case 3: return parts[1].isSymbol("=") && parts[0].text.utf8.elementsEqual(parts[2].text.utf8)
        default: return false
        }
    }
}
