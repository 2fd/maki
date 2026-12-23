/// Lossless lexer for mongosh-like text. The grammar has no division, so `/` always opens a regular expression.
struct MongoScanner {
    struct Token {
        enum Kind { case whitespace, comment, name, string, number, regex, symbol, invalid }
        var kind: Kind
        var range: Range<Int>
        /// False for strings, comments and regular expressions cut by the end of the line or of the text.
        var isTerminated = true
    }

    let units: [UInt16]
    private(set) var position = 0

    init(units: [UInt16], position: Int = 0) {
        self.units = units
        self.position = position
    }

    mutating func next() -> Token? {
        guard let unit = units.unit(at: position) else { return nil }
        let start = position
        if Self.isBlank(unit) { return finish(.whitespace, at: units.end(from: start, while: Self.isBlank)) }
        switch unit {
        case .slash: return slash()
        case .quote, .doubleQuote: return string(mark: unit)
        case .openParen, .closeParen, .openBracket, .closeBracket, .openBrace, .closeBrace, .comma, .colon, .semicolon, .plus, .minus:
            return finish(.symbol, at: start + 1)
        case .dot where units.unit(at: start + 1)?.isDigit != true: return finish(.symbol, at: start + 1)
        default:
            if unit.isDigit || unit == .dot { return number() }
            if unit.isWordPart { return finish(.name, at: units.end(from: start) { $0.isWordPart && !Self.isBlank($0) }) }
            return finish(.invalid, at: start + 1)
        }
    }

    /// Whitespace as in JavaScript.
    static func isBlank(_ unit: UInt16) -> Bool {
        unit.isSpace || unit == 0xA0 || unit == 0xFEFF || unit == 0x2028 || unit == 0x2029
    }

    private mutating func finish(_ kind: Token.Kind, at end: Int, isTerminated: Bool = true) -> Token {
        let start = position
        position = min(end, units.count)
        return Token(kind: kind, range: start..<position, isTerminated: isTerminated)
    }

    private mutating func slash() -> Token {
        switch units.unit(at: position + 1) {
        case .slash: return finish(.comment, at: units.end(from: position) { !$0.isNewline })
        case .star:
            var index = position + 2
            while index < units.count {
                if units[index] == .star, units.unit(at: index + 1) == .slash { return finish(.comment, at: index + 2) }
                index += 1
            }
            return finish(.comment, at: index, isTerminated: false)
        default: return regex()
        }
    }

    private mutating func string(mark: UInt16) -> Token {
        var index = position + 1
        while index < units.count {
            let unit = units[index]
            if unit == mark { return finish(.string, at: index + 1) }
            if unit.isNewline { break }
            if unit == .backslash {
                let isPairedBreak = units.unit(at: index + 1) == .carriageReturn && units.unit(at: index + 2) == .lineFeed
                index += isPairedBreak ? 3 : 2
            } else {
                index += 1
            }
        }
        return finish(.string, at: index, isTerminated: false)
    }

    private mutating func regex() -> Token {
        var index = position + 1
        var isInClass = false
        while index < units.count, !units[index].isNewline {
            switch units[index] {
            case .backslash where units.unit(at: index + 1)?.isNewline == false: index += 1
            case .openBracket: isInClass = true
            case .closeBracket: isInClass = false
            case .slash where !isInClass:
                return finish(.regex, at: units.end(from: index + 1) { $0.isWordPart && !Self.isBlank($0) })
            default: break
            }
            index += 1
        }
        return finish(.regex, at: index, isTerminated: false)
    }

    /// Takes everything that looks like part of a number; the parser validates it.
    private mutating func number() -> Token {
        var index = position
        let isRadix = units[index] == .zero && units.unit(at: index + 1).map { "xXoObB".utf16.contains($0) } == true
        while let unit = units.unit(at: index), (unit.isWordPart && !Self.isBlank(unit)) || unit == .dot {
            index += 1
            let sign = units.unit(at: index)
            if !isRadix, unit.lowercasedASCII == 0x65 /* e */, sign == .plus || sign == .minus { index += 1 }
        }
        return finish(.number, at: index)
    }
}
