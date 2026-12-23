import DBCore
import DBLanguage

/// One statement of what a person or an agent wrote.
struct UserStatement: Sendable {
    /// Without its semicolon.
    let text: String
    /// Where it starts in the whole text, in UTF-16.
    private let start: Int
    private let code: [SQLToken]

    static func all(in text: String) -> [UserStatement] {
        StatementSplitter.split(text, language: .sql(.sqlite)).map { UserStatement(text: $0.text, start: $0.range.lowerBound) }
    }

    init(text: String, start: Int = 0) {
        self.text = text
        self.start = start
        code = SQLLexer.tokenize(text, dialect: .sqlite).filter { !$0.isTrivia }
    }

    // MARK: What it is

    private var head: String? { code.first?.keyword }

    /// It starts or ends a transaction, or a part of one.
    var controlsTransaction: Bool { ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"].contains(head) }
    /// After it, what was changed is saved, or some of it can be.
    var savesTransaction: Bool { ["COMMIT", "END", "RELEASE"].contains(head) }
    /// The number of rows that it changed means something.
    var changesRows: Bool {
        ["INSERT", "REPLACE", "UPDATE", "DELETE"].contains(head) || (head == "WITH" && code.contains { ["INSERT", "REPLACE", "UPDATE", "DELETE"].contains($0.keyword) })
    }

    // MARK: Read-only

    /// Why a session that only reads does not run it. The server may have no read-only mode, so this is a second check after `DBPolicy`, with
    /// rules of its own: a short list of what is known to read, and nothing else.
    var readOnlyProblem: String? {
        guard code.allSatisfy({ $0.defect == nil && $0.kind != .invalid }) else { return "It has text that this app cannot read." }
        guard !code.contains(where: { $0.isSymbol(";") }) else { return "It has more than one statement." }
        var words = code[...]
        if words.first?.keyword == "EXPLAIN" {
            words = words.dropFirst()
            if words.first?.keyword == "QUERY" { words = words.dropFirst(2) }
        } else if words.first?.keyword == "PRAGMA" {
            return Self.problem(ofPragma: Array(words.dropFirst()))
        }
        guard ["SELECT", "WITH", "VALUES"].contains(words.first?.keyword) else { return "Only SELECT, WITH, VALUES, EXPLAIN and the PRAGMAs that ask something can run." }
        for (index, token) in zip(words.indices, words) {
            // Reserved words: nobody can use them as names without quotes.
            if let word = token.keyword, Self.writes.contains(word) { return "\(word) changes the database." }
            let next = index + 1 < words.endIndex ? words[index + 1] : nil
            if token.keyword == "REPLACE", next?.keyword == "INTO" { return "REPLACE changes the database." }
            // SQLite also takes a string for a name.
            guard let name = (token.kind == .string ? token.quotedText : token.name(in: .sqlite))?.folded else { continue }
            if name.hasPrefix("pragma_"), !Self.questions.contains(String(name.dropFirst(7))), !Self.settings.contains(String(name.dropFirst(7))) {
                return "\(name.printable(limit: 60)) can change something."
            }
            if Self.forbidden.contains(name), next?.isSymbol("(") == true { return "\(name)() is not allowed." }
        }
        return nil
    }

    private static func problem(ofPragma words: [SQLToken]) -> String? {
        var words = words[...]
        if words.dropFirst().first?.isSymbol(".") == true { words = words.dropFirst(2) }
        guard let name = words.popFirst()?.name(in: .sqlite)?.folded else { return "This PRAGMA cannot be read." }
        guard !words.isEmpty else { return questions.contains(name) || settings.contains(name) ? nil : "PRAGMA \(name.printable(limit: 60)) can change something." }
        guard questions.contains(name), words.first?.isSymbol("(") == true, words.last?.isSymbol(")") == true, words.count <= 4 else {
            return "PRAGMA \(name.printable(limit: 60)) with a value can change something."
        }
        return nil
    }

    private static let writes: Set = ["INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER"]
    private static let forbidden: Set = ["load_extension", "fts3_tokenizer", "readfile", "writefile", "edit", "eval", "sqlite_log"]
    /// They take the name of what they are about.
    private static let questions: Set = [
        "table_list", "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "quick_check", "integrity_check",
    ]
    private static let settings: Set = [
        "application_id", "collation_list", "compile_options", "data_version", "defer_foreign_keys", "encoding", "foreign_keys", "freelist_count", "function_list",
        "module_list", "page_count", "page_size", "pragma_list", "recursive_triggers", "schema_version", "user_version",
    ]

    // MARK: Errors

    /// The error with its place in the text that the user wrote. The server counts in what it got, which can have other spaces and no comments,
    /// but it has the same tokens.
    func locating(_ error: DBError, in sent: String) -> DBError {
        guard case .server(var failure) = error, let offset = Self.offset(in: failure.message, of: sent) else { return error }
        let tokens = SQLLexer.tokenize(sent, dialect: .sqlite).filter { !$0.isTrivia }
        guard let index = tokens.lastIndex(where: { $0.range.lowerBound <= offset }), index < code.count else { return error }
        let inside = code[index].text == tokens[index].text ? min(offset - tokens[index].range.lowerBound, code[index].range.count) : 0
        failure.position = start + code[index].range.lowerBound + inside
        return .server(failure)
    }

    /// `near "FRM": syntax error at offset 9: SQLITE_ERROR`, or `near "FRM": syntax error around L1:10`. In UTF-16.
    private static func offset(in message: String, of sent: String) -> Int? {
        var bytes: Int?
        if let match = message.firstMatch(of: /at offset (\d{1,9})/) {
            bytes = Int(match.1)
        } else if let match = message.firstMatch(of: /around L(\d{1,9}):(\d{1,9})/), let line = Int(match.1), let column = Int(match.2), line > 0, column > 0 {
            let lines = sent.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            guard line <= lines.count else { return nil }
            bytes = lines.prefix(line - 1).reduce(0) { $0 + $1.count + 1 } + column - 1
        }
        guard let bytes, bytes <= sent.utf8.count else { return nil }
        return String(decoding: sent.utf8.prefix(bytes), as: UTF8.self).utf16.count
    }
}
