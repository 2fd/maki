import DBCore
import DBLanguage

/// Reads the statements that SQLite keeps in its schema, for what no PRAGMA says.
enum DefinitionText {
    struct Index {
        /// The columns and expressions, in order and without `ASC`, `DESC` or `COLLATE`.
        var terms: [String] = []
        var predicate: String?
    }

    /// `nil` when the text cannot be read with certainty.
    static func tokens(_ sql: String) -> [SQLToken]? {
        let tokens = SQLLexer.tokenize(sql, dialect: .sqlite)
        return tokens.contains { $0.defect != nil || $0.kind == .invalid } ? nil : tokens
    }

    /// `CREATE UNIQUE INDEX i ON t (a, lower(b) DESC) WHERE c > 1`
    static func index(_ sql: String) -> Index? {
        guard let tokens = tokens(sql), let start = tokens.firstIndex(where: { $0.isSymbol("(") }) else { return nil }
        var index = Index(), depth = 0, term: [SQLToken] = [], position = start
        list: while position < tokens.count {
            let token = tokens[position]
            position += 1
            if token.isSymbol("(") {
                depth += 1
                if depth == 1 { continue }
            } else if token.isSymbol(")") {
                depth -= 1
                if depth == 0 { break list }
            } else if token.isSymbol(","), depth == 1 {
                index.terms.append(text(ofTerm: term))
                term = []
                continue
            }
            term.append(token)
        }
        guard depth == 0 else { return nil }
        index.terms.append(text(ofTerm: term))
        if let place = tokens[position...].firstIndex(where: { $0.keyword == "WHERE" }) { index.predicate = joined(tokens[(place + 1)...]) }
        return index
    }

    private static func text(ofTerm tokens: [SQLToken]) -> String {
        var depth = 0
        let end = tokens.firstIndex { token in
            if token.isSymbol("(") { depth += 1 } else if token.isSymbol(")") { depth -= 1 }
            return depth == 0 && ["ASC", "DESC", "COLLATE"].contains(token.keyword)
        }
        return joined(tokens[..<(end ?? tokens.count)])
    }

    private static func joined(_ tokens: ArraySlice<SQLToken>) -> String {
        let code = tokens.map { $0.kind == .lineComment || $0.kind == .blockComment ? " " : $0.text }.joined()
        return code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `fts5`, of `CREATE VIRTUAL TABLE t USING fts5(…)`. In small letters, because SQLite does not tell them apart.
    static func module(_ sql: String) -> String? { module(of: tokens(sql) ?? []).map(\.name) }

    private static func module(of tokens: [SQLToken]) -> (name: String, end: Int)? {
        guard let place = tokens.firstIndex(where: { $0.keyword == "USING" }),
              let name = tokens[(place + 1)...].firstIndex(where: { !$0.isTrivia }), let text = tokens[name].name(in: .sqlite) else { return nil }
        return (text.folded, name + 1)
    }

    /// What `CREATE VIRTUAL TABLE t USING fts5(a, content='')` gives to its module, as `a` and `content=''`.
    static func moduleArguments(_ sql: String) -> [String]? {
        guard let tokens = tokens(sql), let module = module(of: tokens) else { return nil }
        guard let start = tokens[module.end...].firstIndex(where: { !$0.isTrivia }) else { return [] }
        guard tokens[start].isSymbol("(") else { return nil }
        var arguments: [String] = [], depth = 0, first = start + 1
        for position in tokens.indices[start...] {
            let token = tokens[position]
            if token.isSymbol("(") { depth += 1 } else if token.isSymbol(")") { depth -= 1 }
            guard depth == 0 || (depth == 1 && token.isSymbol(",")) else { continue }
            arguments.append(joined(tokens[first..<position]))
            first = position + 1
            if depth == 0 { return arguments }
        }
        return nil
    }

    /// With its semicolon, which a comment at the end would hide.
    static func terminated(_ sql: String) -> String { sql + (sql.contains("--") ? "\n;" : ";") }
}

extension DefinitionText {
    static func isOneStatement(_ sql: String) -> Bool { StatementSplitter.split(sql, language: .sql(.sqlite)).count == 1 }
}
