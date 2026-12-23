import DBCore
import DBLanguage

enum SQLPolicy {
    static func assess(_ text: String, dialect: SQLDialect) -> (findings: Findings, count: Int) {
        let statements = StatementSplitter.split(text, language: .sql(dialect))
        var findings = Findings()
        if text.unicodeScalars.contains(where: isForbiddenControl) {
            findings.refuse("The text contains control characters.", kind: .unknown)
        }
        if dialect.has(.legacyMarker), SQLLexer.tokenize(text, dialect: dialect).contains(where: isLegacyMarker) {
            findings.refuse("Legacy SQL is not allowed.", kind: .unknown)
        }
        for statement in statements {
            var analyzer = SQLAnalyzer(tokens: SQLLexer.tokenize(statement.text, dialect: dialect), dialect: dialect)
            findings.merge(analyzer.findings())
        }
        if statements.count == 1 { checkSurroundings(of: statements[0], in: text, dialect: dialect, &findings) }
        return (findings, statements.count)
    }

    private static func isForbiddenControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: false
        case 0..<0x20, 0x7F..<0xA0: true
        default: false
        }
    }

    private static func isLegacyMarker(_ token: SQLToken) -> Bool {
        token.kind == .lineComment && token.text.lowercased().drop { "#- \t".contains($0) }.hasPrefix("legacysql")
    }

    /// The server gets the whole text, not the piece that was analyzed. Outside of that piece there can only be comments and
    /// semicolons: this catches comments that never end and any disagreement between splitter and lexer.
    private static func checkSurroundings(of statement: SourceStatement, in text: String, dialect: SQLDialect, _ findings: inout Findings) {
        let whole = SQLLexer.tokenize(text, dialect: dialect)
        if whole.contains(where: { $0.isTrivia && $0.defect != nil }) {
            findings.refuse("A comment is not closed, or servers read it or a blank in different ways.", kind: .unknown)
        }
        var code = whole.filter { !$0.isTrivia }[...]
        while code.first?.isSymbol(";") == true { code.removeFirst() }
        while code.last?.isSymbol(";") == true { code.removeLast() }
        if dialect.has(.delimiterLines), code.first?.keyword == "DELIMITER" {
            return findings.refuse("DELIMITER is not allowed in read-only mode.")
        }
        let analyzed = SQLLexer.tokenize(statement.text, dialect: dialect).filter { !$0.isTrivia }
        if !code.elementsEqual(analyzed, by: { $0.kind == $1.kind && $0.text.utf8.elementsEqual($1.text.utf8) }) {
            findings.refuse("The text cannot be read as one plain statement.", kind: .unknown)
        }
    }
}
