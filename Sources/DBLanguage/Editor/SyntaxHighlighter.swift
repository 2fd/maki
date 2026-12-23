import DBCore

public struct HighlightToken: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case keyword, string, number, comment, identifier, function, `operator`, parameter
        /// Unterminated or not part of the language.
        case invalid
    }

    /// UTF-16 offsets in the text.
    public let range: Range<Int>
    public let kind: Kind
}

public enum SyntaxHighlighter {
    /// Colored pieces in order, without overlaps. Whitespace has no token.
    public static func tokens(in text: String, language: QueryLanguage) -> [HighlightToken] {
        let units = Array(text.utf16)
        return switch language {
        case .sql(let dialect): sqlTokens(units, dialect: dialect)
        case .redis, .memcached: consoleTokens(units, language: language)
        case .mongo: mongoTokens(units)
        }
    }

    // MARK: SQL

    private static func sqlTokens(_ units: [UInt16], dialect: SQLDialect) -> [HighlightToken] {
        let keywords = Vocabulary.keywordSet(for: .sql(dialect))
        var scanner = SQLScanner(units: units, dialect: dialect)
        var tokens: [HighlightToken] = []
        var isAfterDot = false
        while let lexeme = scanner.next() {
            let kind: HighlightToken.Kind
            switch lexeme.kind {
            case .whitespace: continue
            case .lineComment, .blockComment, .executableComment: kind = .comment
            case .word:
                if !isAfterDot, keywords.contains(uppercased(units[lexeme.range])) {
                    kind = .keyword
                } else {
                    kind = units.unit(at: lexeme.range.upperBound) == .openParen ? .function : .identifier
                }
            case .quotedIdentifier: kind = .identifier
            case .string, .bitString: kind = .string
            case .number: kind = .number
            case .parameter, .variable: kind = .parameter
            case .charsetIntroducer: kind = .keyword
            case .operator, .punctuation: kind = .operator
            case .invalid: kind = .invalid
            }
            isAfterDot = lexeme.kind == .punctuation && units[lexeme.range.lowerBound] == .dot
            let isBroken = lexeme.defect == .malformed || (lexeme.defect == .unterminated && kind != .comment)
            tokens.append(HighlightToken(range: lexeme.range, kind: isBroken ? .invalid : kind))
        }
        return tokens
    }

    private static func uppercased(_ units: ArraySlice<UInt16>) -> String {
        // No keyword is longer; this also keeps long names from being copied.
        guard units.count <= 32 else { return "" }
        return String(decoding: units.map(\.uppercasedASCII), as: UTF16.self)
    }

    // MARK: Redis and memcached

    private static func consoleTokens(_ units: [UInt16], language: QueryLanguage) -> [HighlightToken] {
        let commands = Vocabulary.keywordSet(for: language)
        var tokens: [HighlightToken] = []
        for range in ConsoleLine.lines(in: units) {
            let line = ConsoleLine(units: units, range: range)
            for (index, argument) in line.arguments.enumerated() {
                let word = units.text(in: argument.range)
                let kind: HighlightToken.Kind = if argument.isQuoted {
                    .string
                } else if index == 0 {
                    commands.contains(language == .redis ? word.uppercased() : word.lowercased()) ? .keyword : .function
                } else {
                    Double(word) == nil ? .identifier : .number
                }
                tokens.append(HighlightToken(range: argument.range, kind: kind))
            }
            if line.failure != nil {
                let end = line.arguments.last?.range.upperBound ?? range.lowerBound
                let start = units.end(from: end) { $0.isSpace }
                tokens.append(HighlightToken(range: start..<range.upperBound, kind: .invalid))
            }
        }
        return tokens
    }

    // MARK: MongoDB

    private static func mongoTokens(_ units: [UInt16]) -> [HighlightToken] {
        let keywords = Vocabulary.keywordSet(for: .mongo)
        var scanner = MongoScanner(units: units)
        var tokens: [HighlightToken] = []
        while let token = scanner.next() {
            let kind: HighlightToken.Kind
            switch token.kind {
            case .whitespace: continue
            case .comment: kind = .comment
            case .string: kind = token.isTerminated ? .string : .invalid
            case .regex: kind = token.isTerminated ? .string : .invalid
            case .number: kind = .number
            case .symbol: kind = .operator
            case .invalid: kind = .invalid
            case .name:
                if units[token.range.lowerBound] == .dollar {
                    kind = .keyword
                } else if units.unit(at: token.range.upperBound) == .openParen {
                    kind = .function
                } else {
                    kind = keywords.contains(units.text(in: token.range)) ? .keyword : .identifier
                }
            }
            tokens.append(HighlightToken(range: token.range, kind: kind))
        }
        return tokens
    }
}
