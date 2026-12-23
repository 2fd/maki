/// Finds credentials in SQL and in mongosh-like statements.
///
/// Three rules apply: a value next to a name that announces a secret, every literal after `PASSWORD` or
/// `IDENTIFIED` in statements that manage accounts, and the values that a list of columns announces by position.
/// Comments and literals are searched too, since they may hold statements, JSON or `key=value` connection strings.
struct StatementSecretFinder {
    private typealias Token = StatementScanner.Token

    /// Text being searched. The content of a literal with escapes is searched in its decoded form.
    private struct Source {
        var bytes: [UInt8]
        /// Offset of each byte in the original statement, plus one past the end; `nil` when they are the same.
        var origins: [Int]?

        func original(_ range: Range<Int>) -> Range<Int> {
            guard let origins else { return range }
            return origins[range.lowerBound]..<origins[range.upperBound]
        }
    }

    private static let maximumDepth = 4

    let dialect: StatementDialect
    private(set) var found: FoundSecrets

    init(dialect: StatementDialect, found: FoundSecrets) {
        self.dialect = dialect
        self.found = found
    }

    mutating func scan(_ bytes: [UInt8]) { scan(Source(bytes: bytes), bytes.indices, depth: 0) }

    /// Searches something that is not a statement, such as JSON or a connection string, by the rules for the content of a literal.
    /// - Parameter origins: as in `Source`.
    mutating func scanContent(_ bytes: [UInt8], _ range: Range<Int>, origins: [Int]? = nil) {
        scan(Source(bytes: bytes, origins: origins), range, depth: 1)
    }

    private mutating func scan(_ source: Source, _ range: Range<Int>, depth: Int) {
        var scanner = StatementScanner(bytes: source.bytes, range: range, dialect: dialect)
        var statement: [Token] = []
        while let token = scanner.next() {
            if token.kind == .comment {
                scanContent(of: token, in: source, depth: depth)
            } else if token.kind == .symbol, source.bytes[token.range.lowerBound] == UInt8(ascii: ";") {
                // A connection string in a literal may have `;` in its password.
                analyze(statement, in: source, end: depth == 0 ? token.range.lowerBound : range.upperBound, depth: depth)
                statement.removeAll(keepingCapacity: true)
            } else {
                statement.append(token)
            }
        }
        analyze(statement, in: source, end: range.upperBound, depth: depth)
    }

    private mutating func scanContent(of token: Token, in source: Source, depth: Int) {
        guard !token.content.isEmpty else { return }
        // Nobody nests literals this deep, and what is not searched cannot be trusted.
        guard depth < Self.maximumDepth else { return found.add(source.original(token.range), texts: [source.bytes[token.content]]) }
        let (content, range) = Self.content(of: token, in: source)
        scan(content, range, depth: depth + 1)
    }

    /// The content of a literal, decoded when it has escapes.
    private static func content(of token: Token, in source: Source) -> (Source, Range<Int>) {
        let content = source.bytes[token.content]
        let hasEscapes = (token.doubledQuote.map(content.contains) ?? false) || (token.hasBackslashEscapes && content.contains(UInt8(ascii: "\\")))
        guard hasEscapes else { return (source, token.content) }
        var bytes: [UInt8] = [], origins: [Int] = []
        var index = content.startIndex
        while index < content.endIndex {
            origins.append(source.original(index..<index).lowerBound)
            let isBackslash = token.hasBackslashEscapes && content[index] == UInt8(ascii: "\\")
            let isEscape = (isBackslash || content[index] == token.doubledQuote) && index + 1 < content.endIndex
            let byte = content[isEscape ? index + 1 : index]
            // `\n` and the like only matter as separators.
            bytes.append(isBackslash && "ntr0".utf8.contains(byte) ? UInt8(ascii: "\n") : byte)
            index += isEscape ? 2 : 1
        }
        origins.append(source.original(content.endIndex..<content.endIndex).lowerBound)
        return (Source(bytes: bytes, origins: origins), bytes.indices)
    }

    // MARK: - One statement

    private mutating func analyze(_ tokens: [Token], in source: Source, end: Int, depth: Int) {
        guard !tokens.isEmpty else { return }
        var statement = StatementTokens(tokens, in: source.bytes, end: end)
        if dialect.isSQL {
            statement.markValuesByPosition()
            statement.markDeclaration()
        }
        if dialect.hasDatabaseKeys { statement.markDatabaseKey() }
        markNamedValues(&statement, in: source, isEmbedded: depth > 0)
        for (index, token) in statement.tokens.enumerated() {
            if statement.isSecret[index] {
                let (content, range) = Self.content(of: token, in: source)
                let texts = [source.bytes[token.content], content.bytes[range]]
                found.add(source.original(token.range), texts: texts)
            } else if token.kind == .string {
                scanContent(of: token, in: source, depth: depth)
            }
        }
    }

    private mutating func markNamedValues(_ statement: inout StatementTokens, in source: Source, isEmbedded: Bool) {
        let managesAccounts = dialect.isSQL && Self.managesAccounts(statement)
        /// On after `PASSWORD` or `IDENTIFIED`: from there on, every literal is a secret.
        var hidesLiterals = false
        /// Tokens before this one were already covered by a value.
        var covered = 0
        for index in statement.tokens.indices where index >= covered {
            let name = statement.names[index]
            switch statement.tokens[index].kind {
            case .word, .identifier:
                if hidesLiterals, statement.tokens[index].kind == .identifier { statement.isSecret[index] = true; continue }
                let isAccountPassword = managesAccounts && name == "password"
                if isAccountPassword || (dialect.isSQL && name == "identified") { hidesLiterals = true }
                if isAccountPassword || (hidesLiterals && name == "by") {
                    covered = markBareValue(after: index, &statement, in: source)
                    if covered > index { continue }
                }
                if statement.announcesSecret[index] {
                    covered = markValue(after: index, isText: false, &statement, in: source, isEmbedded: isEmbedded)
                } else if SecretNames.takesSecret(name) || (dialect.authTakesSecret && name == "auth"), statement.isSymbol(index + 1, "(") {
                    covered = statement.markGroup(at: index + 1)
                }
            case .string:
                if hidesLiterals {
                    // `'user'@'host'` names an account.
                    if !statement.isSymbol(index - 1, "@"), !statement.isSymbol(index + 1, "@") { statement.isSecret[index] = true }
                } else if !statement.isSecret[index], statement.announcesSecret[index] {
                    covered = markValue(after: index, isText: true, &statement, in: source, isEmbedded: isEmbedded)
                }
            case .number, .comment, .symbol: break
            }
        }
    }

    /// `CREATE USER`, `ALTER ROLE`, `SET PASSWORD`, `GRANT`… In the definition of a table, `password` is just a column.
    private static func managesAccounts(_ statement: StatementTokens) -> Bool {
        let words = statement.tokens.indices.prefix(8).filter { statement.tokens[$0].kind == .word }.map { statement.names[$0] }
        guard let first = words.first, ["create", "alter", "set", "grant"].contains(first) else { return false }
        let definitions: Set = ["table", "view", "index", "function", "procedure", "trigger", "type", "domain", "schema", "sequence", "event", "policy"]
        return first == "set" || first == "grant" || definitions.isDisjoint(with: words)
    }

    /// Marks the value assigned to the name at `index` and returns the first token after it.
    private mutating func markValue(after index: Int, isText: Bool, _ statement: inout StatementTokens, in source: Source, isEmbedded: Bool) -> Int {
        var next = index + 1
        var isAssigned = false
        while next < statement.tokens.count {
            if statement.isSymbol(next, "=:") { isAssigned = true } else {
                let isConnector = statement.isSymbol(next, isText ? "<>!~,)" : "<>!~")
                    || (statement.tokens[next].kind == .word && ["by", "as", "to", "in", "using", "with", "like", "not"].contains(statement.names[next]))
                guard isConnector else { break }
            }
            next += 1
        }
        let start = next
        while next < statement.tokens.count {
            let token = statement.tokens[next]
            if token.kind == .string || token.kind == .number || (token.kind == .identifier && isAssigned) {
                statement.isSecret[next] = true
                next += 1
            } else if statement.isSymbol(next, "([{") {
                next = statement.markGroup(at: next)
            } else if next > index + 1, statement.isWord(next, ["case"]) {
                next = statement.markCase(at: next)
            } else if token.kind == .word, next > index + 1, statement.isSymbol(next + 1, "(") {
                // `password = md5(…)`, but not `FROM passwords WHERE (…)`.
                next = statement.markGroup(at: next + 1)
            } else if isAssigned, let literal = statement.skipOperand(at: next) {
                next = literal
                if statement.isLiteral(next) { continue }
            } else {
                break
            }
            let operand = next
            while statement.isSymbol(next, "|+") { next += 1 }
            // Adjacent strings are one value, but a number after a value is not part of it.
            guard next > operand || (next < statement.tokens.count && statement.tokens[next].kind == .string) else { break }
        }
        // `password=hunter2 host=…` inside a literal: a value without quotes reaches the next space.
        guard isEmbedded, isAssigned, start < statement.tokens.count else { return next }
        let value = statement.tokens[start]
        let isQuoted = value.kind == .string || value.kind == .identifier
        if isQuoted, value.range.upperBound >= statement.end || !source.bytes[value.range.upperBound].isWordByte { return next }
        return max(next, markRun(from: start, &statement, in: source))
    }

    /// `PASSWORD hunter2`: the server rejects it, but the secret was typed anyway.
    private mutating func markBareValue(after index: Int, _ statement: inout StatementTokens, in source: Source) -> Int {
        let next = index + 1
        guard next < statement.tokens.count, !statement.isSymbol(next, "=(),") else { return index }
        let keywords: Set = ["null", "expire", "history", "reuse", "require", "for", "by", "with", "default", "random", "password", "using", "as"]
        let token = statement.tokens[next]
        guard token.kind == .number || token.kind == .symbol || (token.kind == .word && !keywords.contains(statement.names[next])) else { return index }
        return markRun(from: next, &statement, in: source)
    }

    /// Marks everything from a token to the next white space and returns the first token after it.
    private mutating func markRun(from index: Int, _ statement: inout StatementTokens, in source: Source) -> Int {
        let start = statement.tokens[index].range.lowerBound
        var end = statement.tokens[index].range.upperBound
        while end < statement.end, source.bytes[end] > UInt8(ascii: " ") { end += 1 }
        found.add(source.original(start..<end), texts: [source.bytes[start..<end]])
        var next = index + 1
        while next < statement.tokens.count, statement.tokens[next].range.lowerBound < end { next += 1 }
        return next
    }
}
