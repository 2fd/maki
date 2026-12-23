extension SQLScanner {
    mutating func nextPostgres() -> Lexeme {
        let start = position
        let unit = units[start]
        let next = peek(at: start + 1)
        switch unit {
        case .minus where next == .minus: return postgresLineComment()
        case .slash where next == .star: return postgresBlockComment()
        case .quote: return postgresString(openingAt: start, kind: .string, backslashEscapes: quoting.backslashEscapes)
        case .doubleQuote: return postgresQuotedIdentifier(openingAt: start)
        case .dollar: return postgresDollar()
        case .dot where next?.isDigit == true: return postgresNumber()
        case .dot where next == .dot: return finish(.operator, at: start + 2)
        case .colon: return finish(.operator, at: start + (next == .colon || next == .equal ? 2 : 1))
        case .dot, .comma, .semicolon, .openParen, .closeParen, .openBracket, .closeBracket:
            return finish(.punctuation, at: start + 1)
        default:
            if unit.isDigit { return postgresNumber() }
            if unit.isWordPart { return postgresWord() }
            if Self.isPostgresOperator(unit) { return postgresOperator() }
            return finish(.invalid, at: start + 1, .malformed)
        }
    }

    private mutating func postgresLineComment() -> Lexeme {
        let end = units.end(from: position) { !$0.isNewline && $0 != .nul }
        // Postgres ends the comment at a carriage return; CockroachDB only at a line feed.
        let isLoneReturn = peek(at: end) == .carriageReturn && peek(at: end + 1) != .lineFeed
        return finish(.lineComment, at: end, isLoneReturn ? .ambiguous : nil)
    }

    private mutating func postgresBlockComment() -> Lexeme {
        var index = position + 2
        var depth = 1
        while index < units.count, units[index] != .nul {
            let next = peek(at: index + 1)
            if units[index] == .slash, next == .star {
                depth += 1
                index += 2
            } else if units[index] == .star, next == .slash {
                depth -= 1
                index += 2
                if depth == 0 { return finish(.blockComment, at: index) }
            } else {
                index += 1
            }
        }
        return finish(.blockComment, at: index, .unterminated)
    }

    /// Scans a literal and its continuations: strings separated only by whitespace that includes a newline are one
    /// token, read with the rules of the first piece (`E'a'⏎'b\'c'`).
    private mutating func postgresString(openingAt open: Int, kind: SQLToken.Kind, backslashEscapes: Bool = false,
                                         allowing isAllowed: ((UInt16) -> Bool)? = nil) -> Lexeme {
        var body = open + 1
        var defect: SQLToken.Defect?
        while true {
            let piece = quoted(from: body, by: .quote, backslashEscapes: backslashEscapes, stopsAtNUL: true)
            guard piece.isClosed else { return finish(kind, at: piece.end, .unterminated) }
            // Redshift honours backslashes in plain strings.
            if piece.hasBackslashBeforeQuote { defect = .ambiguous }
            // Bit strings with anything but digits fail in Postgres; CockroachDB reads `b'…'` with escapes.
            if let isAllowed, !units[body..<(piece.end - 1)].allSatisfy(isAllowed) { defect = .malformed }
            guard let continuation = postgresContinuation(after: piece.end) else { return finish(kind, at: piece.end, defect) }
            // CockroachDB does not continue a string over a comment, so the next piece would lose the escapes.
            if continuation.crossesComment, backslashEscapes { defect = .ambiguous }
            body = continuation.body
        }
    }

    private mutating func postgresContinuation(after end: Int) -> (body: Int, crossesComment: Bool)? {
        var index = end
        var hasNewline = false
        var crossesComment = false
        while let unit = peek(at: index) {
            if unit.isSpace {
                hasNewline = hasNewline || unit.isNewline
                index += 1
            } else if unit == .minus, peek(at: index + 1) == .minus {
                crossesComment = true
                index = units.end(from: index) { !$0.isNewline && $0 != .nul }
            } else {
                return unit == .quote && hasNewline ? (index + 1, crossesComment) : nil
            }
        }
        return nil
    }

    private mutating func postgresQuotedIdentifier(openingAt open: Int) -> Lexeme {
        let body = quoted(from: open + 1, by: .doubleQuote, backslashEscapes: false, stopsAtNUL: true)
        guard body.isClosed else { return finish(.quotedIdentifier, at: body.end, .unterminated) }
        return finish(.quotedIdentifier, at: body.end, body.end == open + 2 ? .malformed : nil)
    }

    private mutating func postgresWord() -> Lexeme {
        let start = position
        let next = peek(at: start + 1)
        if next == .quote {
            switch units[start].lowercasedASCII {
            case 0x65 /* e */: return postgresString(openingAt: start + 1, kind: .string, backslashEscapes: true)
            case 0x6E /* n */: return postgresString(openingAt: start + 1, kind: .string, backslashEscapes: quoting.backslashEscapes)
            case 0x62 /* b */:
                return postgresString(openingAt: start + 1, kind: .bitString) { $0 == .zero || $0 == .zero + 1 }
            case 0x78 /* x */: return postgresString(openingAt: start + 1, kind: .bitString) { $0.isHexDigit }
            default: break
            }
        }
        if units[start].lowercasedASCII == 0x75 /* u */, next == .ampersand {
            switch peek(at: start + 2) {
            case .quote: return postgresString(openingAt: start + 2, kind: .string)
            case .doubleQuote: return postgresQuotedIdentifier(openingAt: start + 2)
            default: break
            }
        }
        // CockroachDB reads `b"…"` as bytes with backslash escapes; Postgres, as the name `b` and a quoted name.
        if units[start] == 0x62, next == .doubleQuote { return finish(.word, at: start + 1, .ambiguous) }
        return word(endingAt: units.end(from: start) { $0.isWordPart })
    }

    /// `$1`, `$$…$$` or `$tag$…$tag$`.
    private mutating func postgresDollar() -> Lexeme {
        let start = position
        if peek(at: start + 1)?.isDigit == true {
            return finish(.parameter, at: units.end(from: start + 1) { $0.isDigit })
        }
        let tagEnd = units.end(from: start + 1) { $0.isWordPart && $0 != .dollar }
        guard peek(at: tagEnd) == .dollar else { return finish(.invalid, at: start + 1, .malformed) }
        let delimiter = Array(units[start...tagEnd])
        var index = tagEnd + 1
        while index < units.count, units[index] != .nul {
            if units[index] == .dollar, units.hasPrefix(delimiter, at: index) {
                return finish(.string, at: index + delimiter.count)
            }
            index += 1
        }
        return finish(.string, at: index, .unterminated)
    }

    private mutating func postgresNumber() -> Lexeme {
        let start = position
        if units[start] == .zero, let radix = peek(at: start + 1)?.lowercasedASCII {
            let isDigit: ((UInt16) -> Bool)? = switch radix {
            case 0x78 /* x */: { $0.isHexDigit }
            case 0x6F /* o */: { $0 >= .zero && $0 <= .zero + 7 }
            case 0x62 /* b */: { $0 == .zero || $0 == .zero + 1 }
            default: nil
            }
            if let isDigit {
                let end = digits(from: start + 2, allowsLeadingSeparator: true, where: isDigit)
                if end > start + 2 { return finish(.number, at: end) }
            }
        }
        var end = digits(from: start)
        // `1..10` is a range between two integers.
        if peek(at: end) == .dot, peek(at: end + 1) != .dot { end = digits(from: end + 1) }
        if peek(at: end)?.lowercasedASCII == 0x65 /* e */ {
            let sign = peek(at: end + 1)
            let exponent = sign == .plus || sign == .minus ? end + 2 : end + 1
            if peek(at: exponent)?.isDigit == true { end = digits(from: exponent) }
        }
        return finish(.number, at: end)
    }

    /// Digits with single `_` separators between them.
    private mutating func digits(from start: Int, allowsLeadingSeparator: Bool = false, where isDigit: (UInt16) -> Bool = { $0.isDigit }) -> Int {
        var index = start
        while let unit = peek(at: index) {
            if isDigit(unit) {
                index += 1
            } else if unit == .underscore, index > start || allowsLeadingSeparator, let next = peek(at: index + 1), isDigit(next) {
                index += 2
            } else {
                break
            }
        }
        return index
    }

    // MARK: Operators

    static func isPostgresOperator(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x7E, .bang, .at, .hash, 0x5E, .ampersand, .pipe, .backtick, .question, .plus, .minus, .star, .slash, 0x25,
             .less, .greater, .equal: true
        default: false
        }
    }

    /// An operator is the longest run of operator characters that contains no comment start. It cannot end in `+` or
    /// `-` unless it also contains one of ``~ ! @ # ^ & | ` ? %``.
    private mutating func postgresOperator() -> Lexeme {
        let start = position
        if start < signRunEnd { return finish(.operator, at: start + 1) }
        var end = start
        var lastNonSign = start
        var isSignAllowedLast = false
        while let unit = peek(at: end), Self.isPostgresOperator(unit) {
            let next = peek(at: end + 1)
            if end > start, (unit == .slash && next == .star) || (unit == .minus && next == .minus) { break }
            switch unit {
            case .plus, .minus: break
            case .star, .slash, .less, .greater, .equal: lastNonSign = end
            default: isSignAllowedLast = true
            }
            end += 1
        }
        guard !isSignAllowedLast, lastNonSign + 1 < end else { return finish(.operator, at: end) }
        signRunEnd = end
        return finish(.operator, at: lastNonSign + 1)
    }
}
