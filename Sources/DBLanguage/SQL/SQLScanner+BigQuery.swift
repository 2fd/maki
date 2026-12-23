import DBCore

/// The lexical rules of GoogleSQL: https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/lexical
extension SQLScanner {
    mutating func nextBigQuery() -> Lexeme {
        let start = position
        let unit = units[start]
        let next = peek(at: start + 1)
        // After a dot, `2026_sales` and `select` are names.
        if dotState == .nameFollows { return bigQueryWord() }
        switch unit {
        case .hash: return bigQueryLineComment()
        case .minus where next == .minus: return bigQueryLineComment()
        case .slash where next == .star: return bigQueryBlockComment()
        case .quote, .doubleQuote: return bigQueryString(openingAt: start)
        case .backtick: return bigQueryQuotedName(openingAt: start, kind: .quotedIdentifier)
        case .question: return finish(.parameter, at: start + 1)
        case .at: return bigQueryVariable()
        case .dot:
            if dotState != .dotIsSeparator, next?.isDigit == true { return bigQueryNumber() }
            let lexeme = finish(.punctuation, at: start + 1)
            if next?.isPlainNamePart == true { dotState = .nameFollows }
            return lexeme
        case .openParen, .openBracket, .openBrace, .closeBrace, .comma, .semicolon:
            return finish(.punctuation, at: start + 1)
        case .closeParen, .closeBracket:
            defer { expectPath() }
            return finish(.punctuation, at: start + 1)
        default:
            if unit.isDigit { return isAfterDashOfName ? bigQueryWord() : bigQueryNumber() }
            if unit.isPlainNamePart { return bigQueryPrefixedString() ?? bigQueryWord() }
            // The pages of Google show these where a blank was meant, and they do not say that BigQuery takes them for one.
            if unit.isUnicodeSpace { return finish(.whitespace, at: units.end(from: start) { $0.isUnicodeSpace }, .ambiguous) }
            // An error of the server. As a word, the rest of the text keeps its colors.
            if unit >= 0x80 { return bigQueryWord() }
            if let length = bigQueryOperatorLength() { return finish(.operator, at: start + length) }
            return finish(.invalid, at: start + 1, .malformed)
        }
    }

    /// A dot right after what was just read separates two parts of a path, and is not the start of a number.
    private mutating func expectPath() {
        if peek(at: position) == .dot, peek(at: position + 1)?.isPlainNamePart == true { dotState = .dotIsSeparator }
    }

    // MARK: Comments

    /// The documentation says that a comment ends with its line. If a carriage return alone ends one, there is code after it.
    private mutating func bigQueryLineComment() -> Lexeme {
        var end = units.end(from: position) { !$0.isNewline }
        guard peek(at: end) == .carriageReturn, peek(at: end + 1) != .lineFeed else { return finish(.lineComment, at: end) }
        end = units.end(from: end) { $0 != .lineFeed }
        return finish(.lineComment, at: end, .ambiguous)
    }

    /// They do not nest.
    private mutating func bigQueryBlockComment() -> Lexeme {
        var index = position + 2
        while index < units.count {
            if units[index] == .star, peek(at: index + 1) == .slash { return finish(.blockComment, at: index + 2) }
            index += 1
        }
        return finish(.blockComment, at: index, .unterminated)
    }

    // MARK: Quotes

    /// `r'…'`, `b'…'`, `rb'…'` and `br'…'`.
    private mutating func bigQueryPrefixedString() -> Lexeme? {
        let isPrefix = { (unit: UInt16?) in unit?.lowercasedASCII == 0x72 /* r */ || unit?.lowercasedASCII == 0x62 /* b */ }
        guard isPrefix(units[position]) else { return nil }
        let second = peek(at: position + 1)
        let open = isPrefix(second) && second?.lowercasedASCII != units[position].lowercasedASCII ? position + 2 : position + 1
        guard let mark = peek(at: open), mark == .quote || mark == .doubleQuote else { return nil }
        return bigQueryString(openingAt: open)
    }

    /// A backslash always takes the next character with it: in a raw string both are part of the text, and the quote does not end it.
    /// Two quotes in a row are not an escape.
    private mutating func bigQueryString(openingAt open: Int) -> Lexeme {
        let mark = units[open]
        let isTriple = peek(at: open + 1) == mark && peek(at: open + 2) == mark
        var index = open + (isTriple ? 3 : 1)
        while index < units.count {
            let unit = units[index]
            if unit == .backslash {
                index += 2
            } else if unit == mark {
                if !isTriple { return finish(.string, at: index + 1) }
                if peek(at: index + 1) == mark, peek(at: index + 2) == mark { return finish(.string, at: index + 3) }
                index += 1
            } else if unit.isNewline, !isTriple {
                // The server stops here with an error, and what follows is easier to read as code.
                return finish(.string, at: index, .unterminated)
            } else {
                index += 1
            }
        }
        return finish(.string, at: units.count, .unterminated)
    }

    private mutating func bigQueryQuotedName(openingAt open: Int, kind: SQLToken.Kind) -> Lexeme {
        var index = open + 1
        while index < units.count, units[index] != .backtick, !units[index].isNewline { index += units[index] == .backslash ? 2 : 1 }
        guard index < units.count, units[index] == .backtick else { return finish(kind, at: index, .unterminated) }
        let isReadable = index > open + 1 && GoogleSQLEscapes.decoded(units[(open + 1)..<index]) != nil
        defer { expectPath() }
        return finish(kind, at: index + 1, isReadable ? nil : .malformed)
    }

    // MARK: Words and numbers

    private mutating func bigQueryWord() -> Lexeme {
        let end = units.end(from: position) { $0.isPlainNamePart || ($0 >= 0x80 && !$0.isUnicodeSpace) }
        let isPlain = units[position..<end].allSatisfy { $0 < 0x80 }
        defer { expectPath() }
        return finish(.word, at: end, isPlain ? nil : .malformed)
    }

    /// `my-project-2b.sales.orders`: a name of a project can have dashes without quotes, and parts that start with a digit.
    private var isAfterDashOfName: Bool {
        guard units.unit(at: position - 1) == .minus, units.unit(at: position - 2)?.isPlainNamePart == true else { return false }
        let end = units.end(from: position) { $0.isDigit }
        guard let next = units.unit(at: end) else { return false }
        if next == .dot { return units.unit(at: end + 1).map { $0.isASCIILetter || $0 == .underscore || $0 == .backtick } == true }
        return next.isPlainNamePart
    }

    private mutating func bigQueryNumber() -> Lexeme {
        let start = position
        var end: Int
        if units[start] == .zero, peek(at: start + 1)?.lowercasedASCII == 0x78 /* x */ {
            end = units.end(from: start + 2) { $0.isHexDigit }
        } else {
            end = units.end(from: start) { $0.isDigit }
            if peek(at: end) == .dot { end = units.end(from: end + 1) { $0.isDigit } }
            if peek(at: end)?.lowercasedASCII == 0x65 /* e */ {
                let sign = peek(at: end + 1)
                let digits = sign == .plus || sign == .minus ? end + 2 : end + 1
                if peek(at: digits)?.isDigit == true { end = units.end(from: digits) { $0.isDigit } }
            }
        }
        // `1a` is an error: a blank must be between a number and an alias.
        let wordEnd = units.end(from: end) { $0.isPlainNamePart }
        return finish(.number, at: wordEnd, wordEnd > end ? .malformed : nil)
    }

    /// `@name`, `` @`name` `` and `@@session.name`.
    private mutating func bigQueryVariable() -> Lexeme {
        let start = position
        if peek(at: start + 1) == .backtick { return bigQueryQuotedName(openingAt: start + 1, kind: .parameter) }
        guard peek(at: start + 1) == .at else {
            let end = units.end(from: start + 1) { $0.isPlainNamePart }
            return end == start + 1 ? finish(.operator, at: end) : finish(.parameter, at: end)
        }
        var end = units.end(from: start + 2) { $0.isPlainNamePart }
        guard end > start + 2 else { return finish(.variable, at: end, .malformed) }
        while peek(at: end) == .dot, peek(at: end + 1)?.isPlainNamePart == true { end = units.end(from: end + 1) { $0.isPlainNamePart } }
        return finish(.variable, at: end)
    }

    private mutating func bigQueryOperatorLength() -> Int? {
        let next = peek(at: position + 1)
        switch units[position] {
        case .pipe: return next == .greater || next == .pipe ? 2 : 1
        case .less: return next == .equal || next == .greater || next == .less ? 2 : 1
        case .greater: return next == .equal || next == .greater ? 2 : 1
        case .equal: return next == .greater ? 2 : 1
        case .minus: return next == .greater || next == .equal ? 2 : 1
        case .plus: return next == .equal ? 2 : 1
        case .bang: return next == .equal ? 2 : nil
        case .star, .slash, .ampersand, .caret, .tilde, .colon, .percent: return 1
        default: return nil
        }
    }
}

private extension UInt16 {
    /// What GoogleSQL accepts in a name without quotes.
    var isPlainNamePart: Bool { isASCIILetter || isDigit || self == .underscore }

    var isUnicodeSpace: Bool {
        switch self {
        case 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, .byteOrderMark: true
        default: false
        }
    }
}
