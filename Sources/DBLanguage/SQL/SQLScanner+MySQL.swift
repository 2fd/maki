extension SQLScanner {
    mutating func nextMySQL() -> Lexeme {
        let start = position
        let unit = units[start]
        let next = peek(at: start + 1)
        if dotState == .nameFollows { return mysqlWord() }
        switch unit {
        case .hash: return mysqlLineComment()
        case .minus: return mysqlMinus()
        case .slash where next == .star: return mysqlBlockComment()
        case .doubleQuote where quoting.doubleQuotesAreNames: return mysqlQuoted(openingAt: start, kind: .quotedIdentifier)
        case .quote, .doubleQuote: return mysqlQuoted(openingAt: start, kind: .string)
        case .backtick: return mysqlQuoted(openingAt: start, kind: .quotedIdentifier)
        case .at: return mysqlVariable()
        case .question: return finish(.parameter, at: start + 1)
        case .dot:
            if dotState != .dotIsSeparator, next?.isDigit == true { return mysqlFraction(from: start + 1) }
            let lexeme = finish(.punctuation, at: start + 1)
            if next?.isWordPart == true { dotState = .nameFollows }
            return lexeme
        case .comma, .semicolon, .openParen, .closeParen, .openBrace, .closeBrace:
            return finish(.punctuation, at: start + 1)
        default:
            if unit.isDigit { return mysqlNumber() }
            if unit.isWordPart { return mysqlPrefixedLiteral() ?? mysqlWord() }
            if let length = mysqlOperatorLength() { return finish(.operator, at: start + length) }
            return finish(.invalid, at: start + 1, .malformed)
        }
    }

    // MARK: Comments

    private mutating func mysqlLineComment(_ defect: SQLToken.Defect? = nil) -> Lexeme {
        finish(.lineComment, at: units.end(from: position) { $0 != .lineFeed && $0 != .nul }, defect)
    }

    private mutating func mysqlMinus() -> Lexeme {
        if peek(at: position + 1) == .minus {
            // `--` starts a comment only before whitespace, a control character or the end of the text.
            guard let after = peek(at: position + 2) else { return finish(.lineComment, at: position + 2) }
            if after.isSpace { return mysqlLineComment() }
            // TiDB and Vitess do not accept control characters here.
            if after.isControl { return mysqlLineComment(.ambiguous) }
        }
        return finish(.operator, at: position + (mysqlOperatorLength() ?? 1))
    }

    private mutating func mysqlBlockComment() -> Lexeme {
        let mark = peek(at: position + 2)
        let isExecutable = mark == .bang || (mark?.isASCIILetter == true && peek(at: position + 3) == .bang)
        let kind: SQLToken.Kind = isExecutable ? .executableComment : .blockComment
        var index = position + 2
        var isNested = false
        while index < units.count {
            let next = peek(at: index + 1)
            if units[index] == .star, next == .slash {
                index += 2
                guard isNested else { return finish(kind, at: index) }
                isNested = false
            } else if isExecutable, !isNested, units[index] == .slash, next == .star {
                // Only executable comments accept one level of nesting.
                isNested = true
                index += 2
            } else {
                index += 1
            }
        }
        return finish(kind, at: index, .unterminated)
    }

    // MARK: Quotes

    private mutating func mysqlQuoted(openingAt open: Int, kind: SQLToken.Kind) -> Lexeme {
        let mark = units[open]
        let isName = mark == .backtick || (mark == .doubleQuote && quoting.doubleQuotesAreNames)
        let body = quoted(from: open + 1, by: mark, backslashEscapes: !isName && quoting.backslashEscapes, stopsAtNUL: isName)
        guard body.isClosed else { return finish(kind, at: body.end, .unterminated) }
        return finish(kind, at: body.end, isName && body.end == open + 2 ? .malformed : nil)
    }

    /// `x'41'`, `b'01'` and `N'text'`.
    private mutating func mysqlPrefixedLiteral() -> Lexeme? {
        let open = position + 1
        guard peek(at: open) == .quote else { return nil }
        let isDigit: (UInt16) -> Bool
        switch units[position].lowercasedASCII {
        case 0x6E /* n */: return mysqlQuoted(openingAt: open, kind: .string)
        case 0x78 /* x */: isDigit = { $0.isHexDigit }
        case 0x62 /* b */: isDigit = { $0 == .zero || $0 == .zero + 1 }
        default: return nil
        }
        let end = units.end(from: open + 1, while: isDigit)
        if peek(at: end) == .quote { return finish(.bitString, at: end + 1) }
        // The server stops here with an error; cover the rest of the literal so the editor marks all of it.
        let close = units.end(from: end) { $0 != .quote }
        return finish(.bitString, at: close + 1, close < units.count ? .malformed : .unterminated)
    }

    // MARK: Words and numbers

    private func wordEnd(from start: Int, while isPart: (UInt16) -> Bool = { $0.isWordPart }) -> Int {
        let delimiter = delimiter.flatMap { isPart($0[0]) ? $0 : nil }, wideCharacters = quoting.wideCharacters
        guard delimiter != nil || wideCharacters != nil else { return units.end(from: start, while: isPart) }
        var index = start
        while index < units.count, isPart(units[index]) {
            if let delimiter, units.hasPrefix(delimiter, at: index) { break }
            index += wideCharacters?.length(at: index, in: units) ?? 1
        }
        return index
    }

    private mutating func mysqlWord() -> Lexeme {
        let start = position
        let isAfterDot = dotState == .nameFollows
        let end = wordEnd(from: start)
        var lexeme: Lexeme
        if !isAfterDot, units[start] == .underscore, Self.charsets.contains(units.text(in: start + 1..<end).lowercased()) {
            lexeme = finish(.charsetIntroducer, at: end)
        } else {
            lexeme = word(endingAt: end)
            // MySQL 9 starts a dollar quoted string where older versions and MariaDB see a name.
            if units[start] == .dollar, units[(start + 1)..<end].contains(.dollar) { lexeme.defect = .ambiguous }
        }
        if peek(at: end) == .dot, peek(at: end + 1)?.isWordPart == true { dotState = .dotIsSeparator }
        return lexeme
    }

    private mutating func mysqlNumber() -> Lexeme {
        let start = position
        // The radix letter must be lowercase; otherwise, or with a wrong digit, it is a name.
        if units[start] == .zero, let radix = peek(at: start + 1), radix == 0x78 || radix == 0x62 {
            let end = units.end(from: start + 2) { radix == 0x78 ? $0.isHexDigit : $0 == .zero || $0 == .zero + 1 }
            guard end > start + 2, peek(at: end)?.isWordPart != true else { return mysqlWord() }
            return finish(.number, at: end)
        }
        let end = units.end(from: start) { $0.isDigit }
        guard let unit = peek(at: end) else { return finish(.number, at: end) }
        if unit == .dot { return mysqlFraction(from: end + 1) }
        guard unit.isWordPart else { return finish(.number, at: end) }
        if unit.lowercasedASCII == 0x65 /* e */, let exponent = exponentDigits(after: end) { return finish(.number, at: exponent) }
        return mysqlWord()
    }

    /// Continues a number after its decimal point.
    private mutating func mysqlFraction(from start: Int) -> Lexeme {
        let end = units.end(from: start) { $0.isDigit }
        guard peek(at: end)?.lowercasedASCII == 0x65 /* e */ else { return finish(.number, at: end) }
        if let exponent = exponentDigits(after: end) { return finish(.number, at: exponent) }
        // Several MySQL versions drop `1.e` without an error, which turns `LOAD_FILE 1.e('x')` into a call.
        return finish(.number, at: end + 1, .ambiguous)
    }

    /// End of the exponent whose `e` is at `index`, or nil when no digits follow.
    private mutating func exponentDigits(after index: Int) -> Int? {
        let sign = peek(at: index + 1)
        let start = sign == .plus || sign == .minus ? index + 2 : index + 1
        guard peek(at: start)?.isDigit == true else { return nil }
        return units.end(from: start) { $0.isDigit }
    }

    private mutating func mysqlVariable() -> Lexeme {
        let start = position
        switch peek(at: start + 1) {
        case .quote, .doubleQuote, .backtick:
            return mysqlQuoted(openingAt: start + 1, kind: .variable)
        case .at:
            return mysqlSystemVariable()
        default:
            let end = wordEnd(from: start + 1) { $0 == .dot || ($0 < 0x80 && $0.isWordPart) }
            return end == start + 1 ? finish(.operator, at: end) : finish(.variable, at: end)
        }
    }

    /// `@@name`, `@@global.name`, with optional backticks around each part.
    private mutating func mysqlSystemVariable() -> Lexeme {
        var index = position + 2
        while true {
            if peek(at: index) == .backtick {
                let part = quoted(from: index + 1, by: .backtick, backslashEscapes: false, stopsAtNUL: true)
                guard part.isClosed else { return finish(.variable, at: part.end, .unterminated) }
                index = part.end
            } else {
                let end = wordEnd(from: index)
                if end == index { return finish(.variable, at: end, .malformed) }
                index = end
            }
            guard peek(at: index) == .dot, let next = peek(at: index + 1), next.isWordPart || next == .backtick else {
                return finish(.variable, at: index)
            }
            index += 1
        }
    }

    // MARK: Operators

    /// Length of the operator at the current position, or nil if there is none.
    private mutating func mysqlOperatorLength() -> Int? {
        let next = peek(at: position + 1)
        let isComparison = { (unit: UInt16?) in unit == .equal || unit == .greater || unit == .bang }
        switch units[position] {
        case .minus where next == .greater: return peek(at: position + 2) == .greater ? 3 : 2
        case .less:
            guard isComparison(next) || next == .less else { return 1 }
            return isComparison(peek(at: position + 2)) ? 3 : 2
        case .greater, .equal, .bang: return isComparison(next) || (units[position] == .greater && next == .greater) ? 2 : 1
        case .ampersand: return next == .ampersand ? 2 : 1
        case .pipe: return next == .pipe ? 2 : 1
        case .colon: return next == .equal ? 2 : 1
        case .plus, .minus, .star, .slash, 0x25, 0x5E, 0x7E: return 1
        default: return nil
        }
    }

    private static let charsets: Set<String> = [
        "armscii8", "ascii", "big5", "binary", "cp1250", "cp1251", "cp1256", "cp1257", "cp850", "cp852", "cp866", "cp932",
        "dec8", "eucjpms", "euckr", "gb18030", "gb2312", "gbk", "geostd8", "greek", "hebrew", "hp8", "keybcs2", "koi8r",
        "koi8u", "latin1", "latin2", "latin5", "latin7", "macce", "macroman", "sjis", "swe7", "tis620", "ucs2", "ujis",
        "utf16", "utf16le", "utf32", "utf8", "utf8mb3", "utf8mb4",
    ]
}
