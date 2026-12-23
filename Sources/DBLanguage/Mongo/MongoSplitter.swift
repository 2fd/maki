/// Finds where each command starts and ends without checking that it is valid.
enum MongoSplitter {
    static func extents(in units: [UInt16]) -> [StatementSplitter.Extent] {
        var scanner = MongoScanner(units: units)
        var extents: [StatementSplitter.Extent] = []
        var start: Int?
        var end: Int?
        var depth = 0
        var isOnNewLine = false
        var lastSymbol: UInt16?

        func close(terminatedAt terminatorEnd: Int?) {
            if let start, let end { extents.append(.init(range: start..<end, end: terminatorEnd ?? end)) }
            (start, end, lastSymbol, depth) = (nil, nil, nil, 0)
        }

        while let token = scanner.next() {
            let symbol = token.kind == .symbol ? units[token.range.lowerBound] : nil
            switch token.kind {
            // An open comment counts as code, so that the parser reports it.
            case .whitespace, .comment:
                guard token.isTerminated else { break }
                if units[token.range].contains(where: \.isNewline) { isOnNewLine = true }
                if token.kind == .comment, start == nil { start = token.range.lowerBound }
                continue
            default: break
            }
            if symbol == .semicolon, depth == 0 {
                close(terminatedAt: token.range.upperBound)
                continue
            }
            let isContinued = lastSymbol == .dot || lastSymbol == .comma || lastSymbol == .colon
            if isOnNewLine, depth == 0, end != nil, !isContinued, token.kind == .name || symbol == .openBrace {
                close(terminatedAt: nil)
            }
            switch symbol {
            case .openParen, .openBracket, .openBrace: depth += 1
            case .closeParen, .closeBracket, .closeBrace: depth = max(0, depth - 1)
            default: break
            }
            isOnNewLine = false
            lastSymbol = symbol
            start = start ?? token.range.lowerBound
            end = token.range.upperBound
        }
        close(terminatedAt: nil)
        return extents
    }
}
