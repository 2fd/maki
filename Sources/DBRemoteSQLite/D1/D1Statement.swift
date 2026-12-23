import DBCore
import DBLanguage

/// What goes to D1, which splits a text into statements by itself, and not always well. So the text is one that nobody can read in two ways.
struct D1Statement: Sendable, Hashable, Encodable {
    let sql: String
    /// For `?1`, `?2`…
    var params: [String] = []

    /// A statement that must only read: written again from the tokens that were checked, or refused.
    init(reading text: String) throws {
        let plain = try PlainSQLiteStatement(text)
        (sql, params) = (plain.text, plain.parameters)
    }

    /// A statement of this app. Only a name with a semicolon, or with the marks of a comment, stays as it is: the number of results says if D1
    /// read something else.
    init(own text: String) {
        if let plain = try? D1Statement(reading: text) { self = plain } else { sql = text }
    }

    /// A statement that can change something. It keeps its shape, because SQLite stores the text of a definition.
    init(writing text: String) {
        let tokens = SQLLexer.tokenize(text, dialect: .sqlite)
        let hasRisk = tokens.contains { ($0.kind == .string || $0.kind == .quotedIdentifier) && $0.text.contains(/;|--|\/\*|\*\//) }
        // A definition cannot have parameters.
        let isDefinition = tokens.first { !$0.isTrivia }?.keyword == "CREATE"
        if hasRisk, !isDefinition, let plain = try? D1Statement(reading: text) {
            self = plain
        } else {
            sql = tokens.map(Self.withoutRisk).joined()
        }
    }

    private static func withoutRisk(_ token: SQLToken) -> String {
        switch token.kind {
        case .whitespace: token.text.replacing("\r\n", with: "\n").replacing("\r", with: "\n")
        case .lineComment, .blockComment: token.text.contains(/[;'"`\[\r]/) ? " " : token.text
        default: token.text
        }
    }
}
