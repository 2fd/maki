import DBCore

/// A piece of SQL text. The tokens of a text cover it completely: joining their `text` gives the input back.
public struct SQLToken: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case whitespace
        case lineComment
        case blockComment
        /// MySQL `/*! … */`, MariaDB `/*M! … */` and TiDB `/*T! … */`: reads like a comment, runs as code.
        case executableComment
        /// Unquoted identifier or keyword.
        case word
        /// `"x"` and `U&"x"` in Postgres, `` `x` `` in MySQL and BigQuery, and `"x"`, `` `x` `` and `[x]` in SQLite. In BigQuery one of these can
        /// have a whole path: `` `project.dataset.table` ``.
        case quotedIdentifier
        /// Every character literal, prefix included: `'x'`, `E'x'`, `U&'x'`, `N'x'`, `$tag$x$tag$`, and `"x"` in MySQL and BigQuery, which also
        /// has `r'x'`, `b'x'` and `"""x"""`. SQLite takes a string for a name where it needs one.
        case string
        /// `B'01'` and `X'1F'`.
        case bitString
        case number
        /// `$1` in Postgres, `?` in MySQL and BigQuery, `@x` in BigQuery, and `?1`, `:x`, `@x`, `#x` and `$x` in SQLite.
        case parameter
        /// MySQL `@name`, `@'name'` and `@@global.name`, and BigQuery `@@session.name`.
        case variable
        /// MySQL `_utf8mb4` and the like.
        case charsetIntroducer
        case `operator`
        /// `( ) [ ] { } , . ;`
        case punctuation
        /// A character that starts no token.
        case invalid
    }

    /// Why the token cannot be trusted to mean what it seems. A read-only policy must refuse any statement with one.
    public enum Defect: Sendable, Hashable {
        /// The text ended before the literal, identifier or comment was closed.
        case unterminated
        /// The server rejects this token.
        case malformed
        /// Servers or versions that share the dialect disagree on where this token ends or what it is.
        case ambiguous
    }

    public let kind: Kind
    /// UTF-16 offsets in the text.
    public let range: Range<Int>
    public let text: String
    public let defect: Defect?

    /// Whitespace and real comments: nothing the server runs.
    public var isTrivia: Bool { kind == .whitespace || kind == .lineComment || kind == .blockComment }

    /// The word in ASCII uppercase; `nil` for any other kind. Letters outside ASCII are kept, so `ſelect` is not `SELECT`.
    public var keyword: String? {
        guard kind == .word else { return nil }
        return String(decoding: text.utf8.map { $0 >= 0x61 && $0 <= 0x7A ? $0 & ~0x20 : $0 }, as: UTF8.self)
    }

    /// True for an operator or punctuation token with exactly this text.
    public func isSymbol(_ symbol: String) -> Bool {
        (kind == .operator || kind == .punctuation) && text.utf8.elementsEqual(symbol.utf8)
    }

    /// The identifier as the server reads it: without quotes, and lowercased when the dialect folds it.
    /// `nil` when the token is not an identifier, and when nobody can read it: `U&"…"`, whose escapes depend on a later `UESCAPE`, and a name of
    /// BigQuery with a wrong escape.
    public func name(in dialect: SQLDialect) -> String? {
        switch kind {
        case .word:
            guard dialect.has(.foldedNames) else { return text }
            return String(decoding: text.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }, as: UTF8.self)
        case .quotedIdentifier:
            guard defect != .unterminated, let mark = text.utf8.first else { return nil }
            switch dialect {
            case .postgres, .mysql: return mark == 0x22 || mark == 0x60 ? quotedText : nil
            // `[a[b]` has no escapes.
            case .sqlite: return mark == 0x5B ? String(text.dropFirst().dropLast()) : quotedText
            case .bigquery: return GoogleSQLEscapes.decoded(Array(text.utf16.dropFirst().dropLast()))
            }
        default:
            return nil
        }
    }

    /// Without the first and the last character, and with one quote for each two.
    public var quotedText: String {
        guard let mark = text.utf8.first else { return "" }
        var bytes: [UInt8] = []
        var isPairedMark = false
        for byte in text.utf8.dropFirst().dropLast() {
            if byte == mark, !isPairedMark { isPairedMark = true; continue }
            isPairedMark = false
            bytes.append(byte)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public enum SQLLexer {
    /// Splits the text the way the server does, assuming `standard_conforming_strings = on` for Postgres and an
    /// `sql_mode` without `ANSI_QUOTES` and `NO_BACKSLASH_ESCAPES` for MySQL (RO-4). Never fails: what the server
    /// would reject is kept as tokens with a `defect`.
    public static func tokenize(_ text: String, dialect: SQLDialect) -> [SQLToken] {
        var scanner = SQLScanner(units: Array(text.utf16), dialect: dialect)
        var tokens: [SQLToken] = []
        while let lexeme = scanner.next() {
            tokens.append(SQLToken(kind: lexeme.kind, range: lexeme.range, text: scanner.units.text(in: lexeme.range),
                                   defect: lexeme.defect))
        }
        return tokens
    }
}
