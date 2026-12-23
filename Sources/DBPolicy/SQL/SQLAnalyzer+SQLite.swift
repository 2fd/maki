import DBCore
import DBLanguage

// What only SQLite has: PRAGMAs, tables that are functions, and names written as strings.

extension SQLAnalyzer {
    // MARK: PRAGMA

    /// `PRAGMA [schema.]name`, and `PRAGMA [schema.]name(value)` for the ones that need to know what to show. A value after `=` is the same for
    /// SQLite, but nobody writes a question in that way.
    mutating func analyzePragma() {
        var index = 1
        if isSymbol(".", index + 1) { index += 2 }
        guard let name = sqliteName(at: index)?.lowercasedASCII else { return result.refuse("The PRAGMA could not be read.", kind: .unknown) }
        let hasValue = index + 1 < tokens.count
        if name == SQLitePragmas.place { return refusePlace() }
        guard SQLitePragmas.isRead(name) else {
            let message = "PRAGMA \(printable(name)) \(hasValue ? "changes a setting or the database" : "can change a setting or the database")."
            return result.refuseEffect(message, kind: .administration)
        }
        guard hasValue else { return }
        guard SQLitePragmas.questions.contains(name) else {
            return result.refuseEffect("PRAGMA \(name) changes a setting when it has a value.", kind: .administration)
        }
        // SQLite takes one word, one string or one number, which can have a sign.
        guard isSymbol("(", index + 1), partner[index + 1] == tokens.count - 1, tokens.count - index <= 5 else {
            return result.refuse("Write PRAGMA \(name) with one value between brackets.", kind: .unknown)
        }
    }

    private mutating func refusePlace() { result.refuse("\(SQLitePragmas.place) shows the folder where the database is.") }

    /// `EXPLAIN` and `EXPLAIN QUERY PLAN` never run the statement.
    func skipSQLiteExplain(_ index: inout Int) { if keyword(index) == "QUERY", keyword(index + 1) == "PLAN" { index += 2 } }

    // MARK: Tables

    /// A name can be a string: `SELECT * FROM 'sqlite_dbpage'`.
    private func sqliteName(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        return tokens[index].kind == .string ? tokens[index].quotedText : tokens[index].name(in: dialect)
    }

    /// What a `(` opens, as far as tables go.
    private struct Level { var isInFrom = false }

    /// Checks every name that is in the place of a table: after `FROM`, `JOIN` or a comma in their list, and after `IN`. Some tables of SQLite run
    /// something when they are read, and they need no brackets: `FROM pragma_optimize`, `1 IN pragma_optimize`.
    ///
    /// The words that end the list are reserved, so none of them can be a name that ends it too soon.
    mutating func checkSQLiteTables(from start: Int) {
        var levels = [Level()], expectsTable = false
        for index in tokens.indices.dropFirst(start) {
            if isSymbol("(", index) {
                expectsTable = expectsTable && !["SELECT", "VALUES", "WITH"].contains(keyword(index + 1))
                levels.append(Level(isInFrom: expectsTable))
            } else if isSymbol(")", index) {
                if levels.count > 1 { levels.removeLast() }
                expectsTable = false
            } else if isSymbol(",", index) {
                expectsTable = levels[levels.count - 1].isInFrom
            } else if isSymbol(".", index) {
                continue
            } else if expectsTable, let name = sqliteName(at: index) {
                // `main.t`
                guard !isSymbol(".", index + 1) else { continue }
                expectsTable = false
                checkSQLiteTable(name.lowercasedASCII, at: index)
            } else {
                switch keyword(index) {
                case "FROM" where keyword(index - 1) != "DISTINCT", "JOIN":
                    levels[levels.count - 1].isInFrom = true
                    expectsTable = true
                case "IN": expectsTable = !isSymbol("(", index + 1)
                case "SELECT", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "UNION", "EXCEPT", "INTERSECT", "VALUES": levels[levels.count - 1].isInFrom = false
                default: break
                }
            }
        }
    }

    private mutating func checkSQLiteTable(_ name: String, at index: Int) {
        if name.hasPrefix("pragma_") {
            let pragma = String(name.dropFirst("pragma_".count))
            if pragma == SQLitePragmas.place { return refusePlace() }
            if !SQLitePragmas.isRead(pragma) { result.refuseEffect("\(printable(name)) can change a setting or the database.", kind: .administration) }
            return
        }
        if let effect = dialect.functions.tables[name] { return result.refuseEffect("\(printable(name)) \(effect.message)", kind: effect.kind) }
        // `checkFunction` sees the calls whose name is not a string.
        guard tokens[index].kind == .string, isSymbol("(", index + 1) else { return }
        if let effect = dialect.functions.effect(of: name, schema: nil) {
            result.refuseEffect("\(printable(name))() \(effect.message)", kind: effect.kind)
        } else if !dialect.functions.safe.contains(name) {
            result.noteUnknownFunction(name)
        }
    }
}
