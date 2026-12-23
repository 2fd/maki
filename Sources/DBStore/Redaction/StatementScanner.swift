/// Splits a statement into just enough tokens to find credentials. It accepts any input: a literal that is not closed
/// runs to the end of the text.
struct StatementScanner {
    enum Dialect: CaseIterable { case postgres, mysql, mongo }

    struct Token {
        enum Kind { case word, number, string, comment, symbol
            /// A quoted name.
            case identifier
        }
        var kind: Kind
        /// Includes quotes and prefixes such as `E`.
        var range: Range<Int>
        /// Without the quotes.
        var content: Range<Int>
        /// The quote that is written twice to include it in the literal.
        var doubledQuote: UInt8?
        var hasBackslashEscapes = false
    }

    private let bytes: [UInt8]
    private let dialect: Dialect
    private var position: Int
    private let end: Int

    init(bytes: [UInt8], range: Range<Int>, dialect: Dialect) {
        self.bytes = bytes
        self.dialect = dialect
        position = range.lowerBound
        end = range.upperBound
    }

    mutating func next() -> Token? {
        while position < end {
            let start = position
            let byte = bytes[position]
            if byte <= UInt8(ascii: " ") { position += 1; continue }
            if skipExecutableCommentOpening() { continue }
            if let comment = comment() { return comment }
            switch byte {
            case UInt8(ascii: "'"):
                return literal(.string, from: start, hasBackslashEscapes: dialect != .postgres)
            case UInt8(ascii: "\""):
                return literal(dialect == .postgres ? .identifier : .string, from: start, hasBackslashEscapes: dialect != .postgres)
            case UInt8(ascii: "`") where dialect != .postgres:
                return literal(dialect == .mysql ? .identifier : .string, from: start, hasBackslashEscapes: dialect == .mongo)
            case UInt8(ascii: "$") where dialect == .postgres:
                if let quoted = dollarQuoted() { return quoted }
            default: break
            }
            if byte.isWordByte { return word() }
            position += 1
            return Token(kind: .symbol, range: start..<position, content: start..<position)
        }
        return nil
    }

    private func peek(_ offset: Int) -> UInt8? { position + offset < end ? bytes[position + offset] : nil }

    private mutating func word() -> Token {
        let start = position
        while position < end, bytes[position].isWordByte { position += 1 }
        let range = start..<position
        if peek(0) == UInt8(ascii: "'"), dialect != .mongo {
            let prefix = String(decoding: bytes[range], as: UTF8.self).lowercased()
            if ["e", "n", "b", "x"].contains(prefix) || (dialect == .mysql && prefix.hasPrefix("_")) {
                return literal(.string, from: start, hasBackslashEscapes: dialect == .mysql || prefix == "e")
            }
        }
        return Token(kind: (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[start]) ? .number : .word, range: range, content: range)
    }

    /// Reads a literal whose opening quote is at `position`; `start` is where its prefix begins.
    private mutating func literal(_ kind: Token.Kind, from start: Int, hasBackslashEscapes: Bool) -> Token {
        let quote = bytes[position]
        position += 1
        let contentStart = position
        var contentEnd = end
        while position < end {
            if bytes[position] == UInt8(ascii: "\\"), hasBackslashEscapes {
                position += 2
            } else if bytes[position] != quote {
                position += 1
            } else if dialect != .mongo, peek(1) == quote {
                position += 2
            } else {
                contentEnd = position
                position += 1
                break
            }
        }
        position = min(position, end)
        return Token(kind: kind, range: start..<position, content: contentStart..<contentEnd, doubledQuote: dialect == .mongo ? nil : quote,
                     hasBackslashEscapes: hasBackslashEscapes)
    }

    private mutating func dollarQuoted() -> Token? {
        let start = position
        var tagEnd = position + 1
        while tagEnd < end, bytes[tagEnd].isWordByte, bytes[tagEnd] != UInt8(ascii: "$") { tagEnd += 1 }
        guard tagEnd < end, bytes[tagEnd] == UInt8(ascii: "$") else { return nil }
        let tag = bytes[start...tagEnd]
        let contentStart = tagEnd + 1
        var index = contentStart
        while index < end {
            if bytes[index] == UInt8(ascii: "$"), index + tag.count <= end, bytes[index..<index + tag.count] == tag {
                position = index + tag.count
                return Token(kind: .string, range: start..<position, content: contentStart..<index)
            }
            index += 1
        }
        position = end
        return Token(kind: .string, range: start..<end, content: contentStart..<end)
    }

    /// MySQL runs what is inside `/*! */` and `/*M! */`, so it is read as code. The closing `*/` is left as symbols.
    private mutating func skipExecutableCommentOpening() -> Bool {
        guard dialect == .mysql, peek(0) == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "*") else { return false }
        let mark = peek(2) == UInt8(ascii: "M") ? 3 : 2
        guard peek(mark) == UInt8(ascii: "!") else { return false }
        position += mark + 1
        while let digit = peek(0), (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(digit) { position += 1 }
        return true
    }

    private mutating func comment() -> Token? {
        let start = position
        if peek(0) == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "*") {
            var depth = 1
            position += 2
            while position < end, depth > 0 {
                if peek(0) == UInt8(ascii: "*"), peek(1) == UInt8(ascii: "/") {
                    depth -= 1
                    position += 2
                } else if dialect == .postgres, peek(0) == UInt8(ascii: "/"), peek(1) == UInt8(ascii: "*") {
                    depth += 1
                    position += 2
                } else {
                    position += 1
                }
            }
            // An unclosed comment has no end mark to leave out.
            return Token(kind: .comment, range: start..<position, content: min(start + 2, position)..<(depth == 0 ? position - 2 : position))
        }
        let isLineComment = switch dialect {
        case .postgres: peek(0) == UInt8(ascii: "-") && peek(1) == UInt8(ascii: "-")
        case .mysql: peek(0) == UInt8(ascii: "#") || (peek(0) == UInt8(ascii: "-") && peek(1) == UInt8(ascii: "-") && (peek(2) ?? 0) <= 0x20)
        case .mongo: peek(0) == UInt8(ascii: "/") && peek(1) == UInt8(ascii: "/")
        }
        guard isLineComment else { return nil }
        while position < end, bytes[position] != UInt8(ascii: "\n") { position += 1 }
        // The mark stays in the content, where it is read as harmless symbols.
        return Token(kind: .comment, range: start..<position, content: min(start + 2, position)..<position)
    }
}

extension UInt8 {
    /// Letters, digits, `_`, `$` and every non-ASCII byte.
    var isWordByte: Bool {
        switch self {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "_"), UInt8(ascii: "$"), 0x80...: true
        default: false
        }
    }
}
