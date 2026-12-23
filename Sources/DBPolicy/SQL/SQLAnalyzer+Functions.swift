import DBCore
import DBLanguage

extension SQLAnalyzer {
    /// Checks the call that starts at `index`, if there is one. Any name before a parenthesis counts, whatever is between them, but
    /// not after `AS`: there it is an alias, as in `AS http_logs(path, status)`, or the type of a `CAST`.
    mutating func checkFunction(at index: Int) {
        guard isSymbol("(", index + 1), isName(index), !declaredNames.contains(index), keyword(index - 1) != "AS",
              let exactName = tokens[index].name(in: dialect) else { return }
        let name = exactName.lowercasedASCII
        // MySQL 5.7 finds functions ignoring accents: `SLÉEP(9)`.
        if dialect == .mysql, name.utf8.contains(where: { $0 >= 0x80 }) {
            return result.refuse("Function names with letters outside ASCII are not allowed.", kind: .unknown)
        }
        let isQualified = isSymbol(".", index - 1)
        let schema = isQualified && isName(index - 2) ? tokens[index - 2].name(in: dialect)?.lowercasedASCII : nil
        let displayName = [schema, exactName].compactMap { $0 }.joined(separator: ".")

        let catalog = FunctionCatalog.of(dialect)
        if let effect = catalog.effect(of: name, schema: schema) {
            let message = "\(printable(displayName))() \(effect.message)"
            result.refuse(canBeAlias(index) ? "\(message) If it is an alias, write AS before it." : message, kind: effect.kind)
            // A sequence is how an INSERT gets its key: nothing to warn about.
            if !(isWrite && effect == .sequence) { result.warn(.caution, message) }
            return
        }
        if isQualified {
            // Users can create a function with the name of a known one in any other schema.
            guard dialect == .postgres, schema == "pg_catalog", catalog.safe.contains(exactName) else { return result.noteUnknownFunction(displayName) }
            return
        }
        // In PostgreSQL, `"LOWER"` is not the built-in function.
        if catalog.safe.contains(dialect == .postgres ? exactName : name) || isSyntax(at: index) { return }
        result.noteUnknownFunction(displayName)
    }

    /// `FROM hits http_stats (path, n)`: without `AS`, an alias looks the same as a call.
    private func canBeAlias(_ index: Int) -> Bool {
        if isSymbol(")", index - 1) { return true }
        return isName(index - 1) && keyword(index - 1).map(Self.wordsBeforeParenthesis.contains) != true
    }

    /// True when the name is a keyword or an alias. The function was already looked up in the list of refused ones, so a mistake
    /// here can only lose a warning.
    private func isSyntax(at index: Int) -> Bool {
        let previous = keyword(index - 1)
        if let word = keyword(index) {
            if Self.wordsBeforeParenthesis.contains(word) || (dialect == .mysql && Self.mysqlWordsBeforeParenthesis.contains(word)) { return true }
            if let expected = Self.contextualWords[word], let previous, expected.contains(previous) { return true }
        }
        if previous == "ORDINALITY" || isSymbol("::", index - 1) { return true }
        // `(…) alias (a, b)` and `f() OVER (…)`, but not `DISTINCT ON (a) f(b)`.
        guard isSymbol(")", index - 1), let open = partner[index - 1] else { return false }
        return keyword(open - 1) != "ON" && keyword(open - 1) != "OPERATOR"
    }

    /// Reserved words that can come right before a parenthesis without being a function.
    private static let wordsBeforeParenthesis = words("""
        ALL AND ANY ARRAY AS ASC BETWEEN BY CASE COLLATE CROSS DEFAULT DESC DISTINCT ELSE EXCEPT EXISTS FROM GROUP HAVING ILIKE IN INTERSECT INTERVAL
        INTO IS JOIN LATERAL LIKE LIMIT NOT OFFSET ON ONLY OR RETURNING ROW SELECT SET SOME SYMMETRIC THEN TO UNION USING VALUES VARIADIC WHEN WHERE
        """)
    private static let mysqlWordsBeforeParenthesis = words("""
        BINARY DISTINCTROW DIV ESCAPE INDEX KEY MATCH OF PARTITION REGEXP RLIKE STRAIGHT_JOIN XOR
        """)
    /// Words that are not reserved: syntax only after one of these.
    private static let contextualWords: [String: Set<String>] = [
        "MATERIALIZED": ["AS", "NOT"], "SETS": ["GROUPING"], "OVER": ["NULLS"], "FIRST": ["FETCH"], "NEXT": ["FETCH"], "INSERT": ["THEN"],
        "ZONE": ["TIME"], "CONFLICT": ["ON"], "SYSTEM": ["TABLESAMPLE"],
    ]
}

extension String {
    var lowercasedASCII: String { String(decoding: utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }, as: UTF8.self) }
}
