/// The tokens of one statement, and which of them hold a secret.
struct StatementTokens {
    typealias Token = StatementScanner.Token

    let tokens: [Token]
    /// Lowercase text of names, symbols and of the strings that are short enough to be a name.
    let names: [String]
    /// Whether the name of each one announces a secret.
    let announcesSecret: [Bool]
    var isSecret: [Bool]
    /// Where a value without quotes ends at the latest.
    let end: Int

    init(_ tokens: [Token], in bytes: [UInt8], end: Int) {
        self.tokens = tokens
        self.end = end
        names = tokens.map { token in
            guard token.kind != .string || token.content.count <= 64 else { return "" }
            return String(decoding: bytes[token.content], as: UTF8.self).lowercased()
        }
        announcesSecret = zip(tokens, names).map { token, name in
            switch token.kind {
            case .word, .identifier: SecretNames.isSecret(name)
            case .string: Self.isKey(name) && SecretNames.isSecret(name)
            case .number, .comment, .symbol: false
            }
        }
        isSecret = Array(repeating: false, count: tokens.count)
    }

    /// A string such as `password`, `$.password` or `smtp_password`, but not a sentence.
    private static func isKey(_ name: String) -> Bool {
        name.utf8.allSatisfy { $0.isWordByte || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") }
    }

    var count: Int { tokens.count }

    func isSymbol(_ index: Int, _ symbols: String) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .symbol && symbols.utf8.contains { names[index].utf8.first == $0 }
    }

    func isWord(_ index: Int, _ words: Set<String>) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .word && words.contains(names[index])
    }

    func isLiteral(_ index: Int) -> Bool {
        tokens.indices.contains(index) && (tokens[index].kind == .string || tokens[index].kind == .number)
    }

    mutating func markLiteral(_ index: Int) {
        if isLiteral(index) { isSecret[index] = true }
    }

    /// Marks every literal between a bracket and the one that closes it, and returns the first token after it.
    mutating func markGroup(at index: Int) -> Int {
        var depth = 0
        var next = index
        while next < count {
            if isSymbol(next, "([{") { depth += 1 }
            if isSymbol(next, ")]}") { depth -= 1 }
            markLiteral(next)
            next += 1
            if depth == 0 { break }
        }
        return next
    }

    /// Marks every literal of `CASE … END`, and returns the first token after it.
    mutating func markCase(at index: Int) -> Int {
        var depth = 0
        var next = index
        while next < count {
            if isWord(next, ["case"]) { depth += 1 }
            if isWord(next, ["end"]) { depth -= 1 }
            markLiteral(next)
            next += 1
            if depth == 0 { break }
        }
        return next
    }

    /// Skips the part of an expression that has no literal of its own: the type in `text 'hunter2'` and the name in `salt || 'hunter2'`.
    /// Returns `nil` when no literal of the same value follows.
    func skipOperand(at index: Int) -> Int? {
        // `U&'hunter2'`
        if isWord(index, ["u"]), isSymbol(index + 1, "&"), isLiteral(index + 2) { return index + 2 }
        guard isName(index) else { return nil }
        var next = index + 1
        while isSymbol(next, "."), isName(next + 1) { next += 2 }
        return isSymbol(next, "|+") || (next == index + 1 && next < count && tokens[next].kind == .string) ? next : nil
    }

    private func isName(_ index: Int) -> Bool {
        tokens.indices.contains(index) && (tokens[index].kind == .word || tokens[index].kind == .identifier)
    }
}

// MARK: - Declarations, and keys of encrypted files

extension StatementTokens {
    /// `DECLARE api_key STRING DEFAULT 'secret'`
    mutating func markDeclaration() {
        guard isWord(0, ["declare"]), announcesSecret.contains(true) else { return }
        tokens.indices.forEach { markLiteral($0) }
    }

    /// The PRAGMAs of the extensions that encrypt SQLite, and of the one in macOS.
    private static let keyPragmas: Set = ["key", "rekey", "hexkey", "hexrekey", "textkey", "textrekey"]

    /// Marks everything after `PRAGMA [schema.]key`, and after the `KEY` of an `ATTACH`.
    mutating func markDatabaseKey() {
        guard let start = tokens.indices.first(where: { !isWord($0, ["explain", "query", "plan"]) }) else { return }
        var name: Int?
        if isWord(start, ["pragma"]) {
            let last = isSymbol(start + 2, ".") ? start + 3 : start + 1
            if last < count, Self.keyPragmas.contains(names[last]) { name = last }
        } else if isWord(start, ["attach"]) {
            name = tokens.indices.first { $0 > start + 1 && isWord($0, ["key"]) }
        }
        guard let name else { return }
        for index in tokens.indices where index > name && tokens[index].kind != .symbol { isSecret[index] = true }
    }
}

// MARK: - Values announced by a column in another place

extension StatementTokens {
    private struct ColumnList {
        var count: Int
        var secrets: Set<Int>
        /// The first token after the bracket that closes it.
        var end: Int
    }

    /// Marks the values that belong to a secret column by their position:
    ///
    /// - `(name, password) VALUES ('ada', 'hunter2')` of an `INSERT` or `REPLACE`, anywhere in the statement.
    /// - `(name, password) = ('ada', 'hunter2')`, also with `IN`, and `v (name, password) AS (VALUES …)`.
    /// - `(VALUES ('ada', 'hunter2')) AS v (name, password)`.
    mutating func markValuesByPosition() {
        guard announcesSecret.contains(true) else { return }
        let closing = matchingBrackets()
        var index = 0
        /// Columns of the last `INSERT`, until its values appear.
        var inserted: ColumnList?
        while index < count {
            if isWord(index, ["insert", "replace"]), let list = insertedColumns(after: index) {
                inserted = list
                index = list.end
            } else if isWord(index, ["values"]) || (isWord(index, ["value"]) && isSymbol(index + 1, "(")) {
                let list = inserted ?? aliasColumns(ofValuesAt: index, closing)
                inserted = nil
                index = list.map { markRows(from: index + 1, at: 1, of: $0) } ?? index + 1
            } else if let list = columnList(at: index) {
                index = markCounterpart(of: list)
            } else {
                index += 1
            }
        }
    }

    /// Where each round bracket right before `VALUES` closes.
    private func matchingBrackets() -> [Int: Int] {
        var open: [Int] = [], closing: [Int: Int] = [:]
        for index in tokens.indices {
            if isSymbol(index, "(") { open.append(index) }
            if isSymbol(index, ")"), let start = open.popLast(), isWord(start + 1, ["values"]) { closing[start] = index }
        }
        return closing
    }

    /// The names between two brackets, or `nil` if there is anything else in them.
    private func columnList(at open: Int) -> ColumnList? {
        guard isSymbol(open, "(") else { return nil }
        var column = 0
        var secrets: Set<Int> = []
        for index in open + 1..<max(count, open + 1) {
            if isSymbol(index, ")") { return ColumnList(count: column + 1, secrets: secrets, end: index + 1) }
            if isSymbol(index, ",") {
                column += 1
            } else if tokens[index].kind != .symbol {
                if announcesSecret[index] { secrets.insert(column) }
            } else if !isSymbol(index, ".[]") {
                return nil
            }
        }
        return nil
    }

    /// `INTO users (name, password)`, or only the list in a `MERGE`.
    private func insertedColumns(after insert: Int) -> ColumnList? {
        var index = insert + 1
        // `replace(name, 'a', 'b')` is a function.
        if isWord(insert, ["replace"]), isSymbol(index, "(") { return nil }
        while index < count, !isSymbol(index, "(") {
            // `PARTITION (p0, p1)`
            if isWord(index, ["partition"]), let partitions = columnList(at: index + 1) {
                index = partitions.end
                continue
            }
            let endsWithoutList = isWord(index, ["insert", "replace", "values", "value", "select", "set", "default"]) && !isWord(index - 1, ["into"])
            guard !endsWithoutList, tokens[index].kind != .number, tokens[index].kind != .symbol || isSymbol(index, ".") else { return nil }
            index += 1
        }
        return columnList(at: index)
    }

    /// The names that an alias gives to `VALUES` in brackets.
    private func aliasColumns(ofValuesAt index: Int, _ closing: [Int: Int]) -> ColumnList? {
        guard let close = closing[index - 1] else { return nil }
        var next = close + 1
        if isWord(next, ["as"]) { next += 1 }
        return columnList(at: next + 1)
    }

    /// Marks what a list of columns is compared or assigned to, and returns the first token after it.
    private mutating func markCounterpart(of list: ColumnList) -> Int {
        guard !list.secrets.isEmpty else { return list.end }
        var next = list.end
        while isSymbol(next, "=<>!") || isWord(next, ["in", "not", "row", "any", "all", "some"]) { next += 1 }
        if next == list.end {
            while isWord(next, ["as", "not", "materialized"]) { next += 1 }
            guard next > list.end, isSymbol(next, "(") else { return list.end }
        }
        guard isSymbol(next, "(") else {
            // `lower(password) = 'hunter2'`
            markLiteral(next)
            return next
        }
        var first = next + 1
        while isWord(first, ["row", "values", "value"]) { first += 1 }
        return markRows(from: next, at: isSymbol(first, "(") ? 2 : 1, of: list, endsWithBracket: true)
    }

    /// Marks the values of the secret columns in the rows that follow, and returns the first token that is not of them.
    ///
    /// - Parameters:
    ///   - rowDepth: how many brackets are open inside a row.
    ///   - endsWithBracket: the rows are inside of a bracket that is the first token.
    private mutating func markRows(from start: Int, at rowDepth: Int, of list: ColumnList, endsWithBracket: Bool = false) -> Int {
        var depth = 0, column = 0, rowStart = start
        /// False after something that does not belong between rows. A mistake there must not leave the next ones out.
        var isRow = true
        /// True after the `FROM` of a row that is a `SELECT`: what follows is not a value.
        var isPastValues = false
        for index in start..<max(count, start) {
            if isSymbol(index, "([{") {
                depth += 1
                if depth == rowDepth { (column, rowStart, isPastValues) = (0, index, false) }
            } else if isSymbol(index, ")]}") {
                // With other values than columns, nothing says which one is the secret.
                if depth == rowDepth, isRow, !isPastValues, column + 1 != list.count { (rowStart..<index).forEach { markLiteral($0) } }
                depth -= 1
                if depth < 0 { return index }
                if depth == 0, endsWithBracket { return index + 1 }
            } else if depth == 0 {
                if isWord(index, ["on", "as", "returning", "when", "insert", "replace"]) { return index }
                if !isSymbol(index, ","), !isWord(index, ["row", "values", "value"]) { isRow = false }
            } else if depth == rowDepth, isSymbol(index, ",") {
                column += 1
            } else if depth == rowDepth, isWord(index, ["from"]) {
                isPastValues = true
            } else if depth >= rowDepth, !isPastValues, list.secrets.contains(column) {
                markLiteral(index)
            }
        }
        return count
    }
}
