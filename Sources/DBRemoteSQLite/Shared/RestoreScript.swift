import DBCore
import DBLanguage
import DBSQLite

/// An SQL file, statement by statement, as a service has to run it. The services have no mode for restores, so what is only for `sqlite3`
/// stays out, and so does the transaction of the file: each service has a way of its own.
struct RestoreScript {
    enum Kind: String, Sendable { case table = "TABLE", view = "VIEW", index = "INDEX", trigger = "TRIGGER" }

    enum Action: Hashable, Sendable {
        case creation(Kind, name: String)
        case insertion(table: String)
        /// The last number of an `AUTOINCREMENT`.
        case sequence(table: String?)
        case other
    }

    struct Statement: Sendable {
        let action: Action
        let text: String
        let line: Int
        /// For the progress: it has no values.
        let summary: String
    }

    private var reader: SQLScriptReader
    private var isOpen = false
    /// What the file has and the database will not.
    private(set) var warnings: [String] = []

    init(_ input: DumpReader) throws { reader = try SQLScriptReader(input, dialect: .sqlite, statementLimit: Self.statementLimit) }

    /// A value has a few megabytes at most in both services.
    private static let statementLimit = 32 << 20

    var offset: Int64 { reader.offset }

    /// The next one that has to run.
    mutating func next() throws -> Statement? {
        while let item = try reader.next() {
            if Task.isCancelled { throw DBError.cancelled }
            if let refusal = item.refusal { throw DBError.unsupported(refusal) }
            guard case .statement(let statement) = item else { throw DBError.unsupported("The file has something that is not a statement of SQLite.") }
            guard let action = try action(of: statement) else { continue }
            return Statement(action: action, text: try statement.text(), line: statement.line, summary: statement.summary.printable(limit: 100))
        }
        if isOpen { throw DBError.file("The file is cut: it starts a transaction and does not end it.") }
        return nil
    }

    /// The rest of a statement can have megabytes of values.
    private static let head = 4_096

    /// `nil` for what does not run.
    private mutating func action(of statement: SQLScriptStatement) throws -> Action? {
        let start = String(decoding: statement.bytes.prefix(Self.head), as: UTF8.self)
        let words = SQLLexer.tokenize(start, dialect: .sqlite).filter { !$0.isTrivia }
        let name = statement.objectName.last ?? "", verb = words.first?.keyword ?? ""
        switch verb {
        case "BEGIN": isOpen = true
        case "COMMIT", "END": isOpen = false
        // Statistics, which the service makes by itself if it uses them, and questions.
        case "ANALYZE", "SELECT": break
        case "PRAGMA": leaveOut(words)
        case "CREATE":
            if name.folded == "sqlite_sequence" { return nil }
            guard let kind = Kind(rawValue: statement.objectKind), !name.isEmpty else { throw refusal(of: statement) }
            return .creation(kind, name: name)
        case "INSERT", "REPLACE":
            guard !name.isEmpty else { throw refusal(of: statement) }
            if name.folded == "sqlite_sequence" { return .sequence(table: words.first { $0.kind == .string }?.quotedText) }
            if name.folded.hasPrefix("sqlite_") { return nil }
            // `INSERT INTO f(f) VALUES('rebuild')` is an order for a full-text index.
            let isOrder = words.count > 5 && words[3].isSymbol("(") && words[4].name(in: .sqlite)?.folded == name.folded && words[5].isSymbol(")")
            return isOrder ? .other : .insertion(table: name)
        case "DELETE": return name.folded == "sqlite_sequence" ? nil : .other
        case "UPDATE", "DROP", "ALTER": return .other
        default: throw refusal(of: statement)
        }
        return nil
    }

    private func refusal(of statement: SQLScriptStatement) -> DBError {
        .unsupported("Line \(statement.line): \(statement.summary.printable(limit: 100)) is not usual in a dump, and this app does not send it.")
    }

    private mutating func leaveOut(_ words: [SQLToken]) {
        let names = words.dropFirst().prefix { !$0.isSymbol("=") && !$0.isSymbol("(") }.compactMap { $0.name(in: .sqlite)?.folded }
        guard let name = names.last, words.count > names.count + 1, ["user_version", "application_id"].contains(name) else { return }
        warnings.append("The file sets \(name), which its app may use, and this database cannot keep it.")
    }

    // MARK: Before the first statement

    struct Contents: Sendable {
        var creations: [(kind: Kind, name: String)] = []
        /// Tables that get rows and that the file does not make.
        var filled: [String] = []
        var statements = 0

        var relations: Set<String> { Set(creations.filter { $0.kind == .table || $0.kind == .view }.map(\.name.folded)) }
    }

    /// Reads the file to its end, so that what cannot be restored is known before anything changes.
    static func survey(_ input: DumpReader) throws -> Contents {
        var script = try RestoreScript(input), contents = Contents(), known: Set<String> = []
        while let statement = try script.next() {
            contents.statements += 1
            switch statement.action {
            case .creation(let kind, let name):
                contents.creations.append((kind, name))
                known.insert(name.folded)
            case .insertion(let table): if known.insert(table.folded).inserted { contents.filled.append(table) }
            case .sequence, .other: break
            }
        }
        return contents
    }

    /// The statements for the counter of one table. The counters of the tables that are not in the file stay.
    static func sequence(_ text: String, of table: String?) -> [String] {
        (table.map { ["DELETE FROM sqlite_sequence WHERE name = \(SQLiteLiteral.text($0))"] } ?? []) + [text]
    }
}
