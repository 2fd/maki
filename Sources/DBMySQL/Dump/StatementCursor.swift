import Foundation

/// This app cannot tell what a statement does, or to what.
struct UnreadableStatement: Error {}

/// Reads a statement word by word.
struct StatementCursor {
    typealias Token = StatementScanner.Token

    private var scanner: StatementScanner
    private var ahead: [Token] = []
    private(set) var lastEnd = 0

    init(_ statement: Data, _ rules: StatementScanner.Rules) { scanner = StatementScanner(statement, rules) }

    var versions: Set<Int>? { scanner.versions }
    var dependsOnEscapes: Bool { scanner.dependsOnEscapes }
    var isUnclear: Bool { scanner.isUnclear }

    static let all = Data("*".utf8)

    private func bytes(of token: Token) -> Data { scanner.bytes.subdata(in: token.range) }

    // MARK: Looking

    mutating func token(_ index: Int = 0) -> Token? {
        while ahead.count <= index, let token = scanner.next() { ahead.append(token) }
        return index < ahead.count ? ahead[index] : nil
    }

    var isAtEnd: Bool { mutating get { token() == nil } }

    /// In uppercase. The longest ones of MySQL have half as many letters.
    mutating func keyword(_ index: Int = 0) -> String? {
        guard let token = token(index), token.kind == .word, token.range.count <= 64 else { return nil }
        let word = scanner.bytes[token.range]
        return word.allSatisfy { $0 < 0x80 } ? String(decoding: word, as: UTF8.self).uppercased() : nil
    }

    mutating func isAt(_ symbol: Character, _ index: Int = 0) -> Bool {
        guard let token = token(index), token.kind == .symbol else { return false }
        return scanner.bytes[token.range.lowerBound] == symbol.asciiValue
    }

    mutating func isAt(anyOf words: Set<String>) -> Bool { keyword().map(words.contains) ?? false }

    // MARK: Moving

    mutating func advance() {
        guard token() != nil else { return }
        lastEnd = ahead.removeFirst().range.upperBound
    }

    mutating func takeWord() -> String? {
        guard let word = keyword() else { return nil }
        advance()
        return word
    }

    /// Skips the words if they are the next ones.
    @discardableResult
    mutating func skip(_ words: String...) -> Bool {
        for (index, word) in words.enumerated() where keyword(index) != word { return false }
        words.forEach { _ in advance() }
        return true
    }

    @discardableResult
    mutating func skip(anyOf words: Set<String>) -> Bool {
        guard isAt(anyOf: words) else { return false }
        advance()
        return true
    }

    @discardableResult
    mutating func skip(symbol: Character) -> Bool {
        guard isAt(symbol) else { return false }
        advance()
        return true
    }

    /// The next token, or all of a group in parentheses.
    mutating func pass() {
        guard skip(symbol: "(") else { return advance() }
        leaveGroup()
    }

    /// Goes to the end of the group that it is in.
    mutating func leaveGroup() {
        var depth = 1
        while depth > 0, !isAtEnd {
            depth += isAt("(") ? 1 : isAt(")") ? -1 : 0
            advance()
        }
    }

    /// Goes to the first of the words that is outside parentheses, or to the end.
    mutating func pass(to words: Set<String>) { while !isAtEnd, !isAt(anyOf: words) { pass() } }

    // MARK: Parts

    /// The parts of `other.users`, with their quotes. `*` stands for all, as in `other.*`.
    mutating func takeName() throws(UnreadableStatement) -> [Data] {
        var parts: [Data] = []
        repeat {
            guard let token = token() else { throw UnreadableStatement() }
            switch token.kind {
            // With `ANSI_QUOTES`, what looks like a string is a name.
            case .word, .quotedName, .doubleQuoted: break
            case .number where !parts.isEmpty: break
            case .symbol where !parts.isEmpty && isAt("*"): break
            default: throw UnreadableStatement()
            }
            parts.append(bytes(of: token))
            advance()
        } while skip(symbol: ".")
        // Some versions skip a `1.e` without an error, so for them `other 1.e.users` is a table of `other`.
        if let next = token(), next.kind == .number || StatementScanner.isDigit(scanner.bytes[next.range.lowerBound]) { throw UnreadableStatement() }
        guard parts.count - (parts.last == Self.all ? 1 : 0) <= 2 else { throw UnreadableStatement() }
        return parts
    }

    /// `` `root`@`%` ``, `'root'@'%'`, `root@localhost`, `CURRENT_USER()` or the name of a role.
    mutating func skipAccount() {
        advance()
        if token()?.kind == .variable { return advance() }
        if skip(symbol: "@") { return advance() }
        if skip(symbol: "(") { skip(symbol: ")") }
    }

    /// The name of a character set or a collation, with or without quotes.
    mutating func takeSetting() -> String? {
        guard let text = text(of: token()), text.isWord, text.utf8.first.map(StatementScanner.isDigit) == false else { return nil }
        advance()
        return text
    }

    /// Without quotes.
    private func text(of token: Token?) -> String? { token.map { String(decoding: bytes(of: $0), as: UTF8.self).trimmingCharacters(in: ["'", "\"", "`"]) } }

    /// `@@session.sql_mode`, `` @`x` `` or `sql_mode`, in lowercase and without quotes.
    mutating func takeVariable() -> String? {
        guard let token = token(), [.word, .quotedName, .variable].contains(token.kind) else { return nil }
        advance()
        return String(decoding: bytes(of: token), as: UTF8.self).lowercased().filter { !"`'\"".contains($0) }
    }
}
