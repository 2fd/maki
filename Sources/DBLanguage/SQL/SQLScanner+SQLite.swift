import DBCore

/// The rules of `sqlite3GetToken`, in `tokenize.c`.
///
/// Where the versions of SQLite, or the engines that read its SQL, do not agree, the token has the defect `ambiguous`.
extension SQLScanner {
    mutating func nextSQLite() -> Lexeme {
        let start = position
        let unit = units[start]
        let next = peek(at: start + 1)
        switch unit {
        // New versions skip a byte order mark between two tokens. In the old ones it is a letter.
        case .byteOrderMark: return finish(.whitespace, at: start + 1, .ambiguous)
        case .minus where next == .minus: return finish(.lineComment, at: units.end(from: start) { $0 != .lineFeed && $0 != .nul })
        case .slash where next == .star: return sqliteBlockComment()
        case .quote: return sqliteQuoted(kind: .string)
        case .doubleQuote, .backtick: return sqliteQuoted(kind: .quotedIdentifier)
        case .openBracket: return sqliteBracketedName()
        case .question: return finish(.parameter, at: units.end(from: start + 1) { $0.isDigit })
        case .dollar, .at, .hash, .colon: return sqliteVariable()
        case .dot where next?.isDigit != true: return finish(.punctuation, at: start + 1)
        case .comma, .semicolon, .openParen, .closeParen: return finish(.punctuation, at: start + 1)
        default:
            if unit.isDigit || unit == .dot { return sqliteNumber() }
            if unit.lowercasedASCII == 0x78 /* x */, next == .quote { return sqliteBlob() }
            // Unlike in `word(endingAt:)`, every engine reads the letters outside ASCII in the same way.
            if unit.isWordPart { return finish(.word, at: units.end(from: start) { $0.isWordPart }) }
            if let length = sqliteOperatorLength() { return finish(.operator, at: start + length) }
            return finish(.invalid, at: start + 1, .malformed)
        }
    }

    /// SQLite takes a comment without an end for a good one. It is a defect here, because what comes after it depends on who joins the text.
    private mutating func sqliteBlockComment() -> Lexeme {
        var index = position + 2
        while index < units.count, units[index] != .nul {
            if units[index] == .star, peek(at: index + 1) == .slash { return finish(.blockComment, at: index + 2) }
            index += 1
        }
        return finish(.blockComment, at: index, .unterminated)
    }

    private mutating func sqliteQuoted(kind: SQLToken.Kind) -> Lexeme {
        let body = quoted(from: position + 1, by: units[position], backslashEscapes: false, stopsAtNUL: true)
        // A quote after this one would make the literal longer.
        _ = peek(at: body.end)
        return finish(kind, at: body.end, body.isClosed ? nil : .unterminated)
    }

    /// `[a "b"]` ends at the first bracket: there is no way to write one inside.
    private mutating func sqliteBracketedName() -> Lexeme {
        let end = units.end(from: position + 1) { $0 != .closeBracket && $0 != .nul }
        guard end < units.count, units[end] == .closeBracket else { return finish(.quotedIdentifier, at: end, .unterminated) }
        return finish(.quotedIdentifier, at: end + 1)
    }

    /// `x'1F'`, with pairs of digits.
    private mutating func sqliteBlob() -> Lexeme {
        let digits = units.end(from: position + 2) { $0.isHexDigit }
        let isRight = peek(at: digits) == .quote && (digits - position).isMultiple(of: 2)
        let close = units.end(from: digits) { $0 != .quote && $0 != .nul }
        guard close < units.count, units[close] == .quote else { return finish(.bitString, at: close, .unterminated) }
        return finish(.bitString, at: close + 1, isRight ? nil : .malformed)
    }

    /// `:a`, `@a`, `#a` and `$a`, and also `$a::b(c;d)`, whose brackets can have anything but blanks. Only some builds read the last form.
    private mutating func sqliteVariable() -> Lexeme {
        var index = position + 1, length = 0, isTcl = false
        while let unit = peek(at: index) {
            if unit.isWordPart {
                length += 1
                index += 1
            } else if unit == .openParen, length > 0 {
                let close = units.end(from: index + 1) { $0 != .closeParen && $0 != .nul && !$0.isSpace }
                guard peek(at: close) == .closeParen else { return finish(.invalid, at: close, .malformed) }
                return finish(.parameter, at: close + 1, .ambiguous)
            } else if unit == .colon, peek(at: index + 1) == .colon {
                isTcl = true
                index += 2
            } else {
                break
            }
        }
        guard length > 0 else { return finish(.invalid, at: index, .malformed) }
        return finish(.parameter, at: index, isTcl ? .ambiguous : nil)
    }

    /// `1_000` is a number since version 3.46, and an error before.
    private mutating func sqliteNumber() -> Lexeme {
        let start = position
        let isDigit = { (unit: UInt16) in unit.isDigit || unit == .underscore }
        var end: Int
        if units[start] == .zero, peek(at: start + 1)?.lowercasedASCII == 0x78 /* x */, peek(at: start + 2)?.isHexDigit == true {
            end = units.end(from: start + 2) { $0.isHexDigit || $0 == .underscore }
        } else {
            end = units.end(from: start, while: isDigit)
            if peek(at: end) == .dot { end = units.end(from: end + 1, while: isDigit) }
            if peek(at: end)?.lowercasedASCII == 0x65 /* e */ {
                let sign = peek(at: end + 1)
                let digits = sign == .plus || sign == .minus ? end + 2 : end + 1
                if peek(at: digits)?.isDigit == true { end = units.end(from: digits, while: isDigit) }
            }
        }
        _ = peek(at: end)
        // `1.load_extension` is one piece, and an error.
        let wordEnd = units.end(from: end) { $0.isWordPart }
        return finish(.number, at: wordEnd, wordEnd > end ? .malformed : nil)
    }

    private mutating func sqliteOperatorLength() -> Int? {
        let next = peek(at: position + 1)
        switch units[position] {
        case .minus where next == .greater: return peek(at: position + 2) == .greater ? 3 : 2
        case .equal: return next == .equal ? 2 : 1
        case .less: return next == .equal || next == .greater || next == .less ? 2 : 1
        case .greater: return next == .equal || next == .greater ? 2 : 1
        case .bang: return next == .equal ? 2 : nil
        case .pipe: return next == .pipe ? 2 : 1
        case .minus, .plus, .star, .slash, .percent, .ampersand, .tilde: return 1
        default: return nil
        }
    }
}
