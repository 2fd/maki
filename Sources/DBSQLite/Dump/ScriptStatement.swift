import DBCore
import DBLanguage

/// The statements of a dump that a restore does not run as they are, told by how they start. Any other thing is `other`, and SQLite decides.
enum ScriptStatement: Equatable {
    enum Kind: String { case table, view, index, trigger }

    case begin, commit
    /// The restore does it by itself, or it is not needed.
    case leftOut
    case refused(String)
    /// `INSERT INTO sqlite_sequence VALUES('t', 5)`. The table is `nil` if it is written in another way.
    case sequence(table: String?)
    case creation(Kind, name: String)
    case insertion(table: String)
    /// `INSERT INTO f(f) VALUES('rebuild')`, for a full-text index. It is not a row.
    case order(table: String)
    case other

    /// The rest of a statement can be hundreds of megabytes of values.
    private static let head = 4_096

    init(_ text: String) {
        let isLong = text.utf8.count > Self.head
        var tokens = SQLLexer.tokenize(isLong ? String(decoding: text.utf8.prefix(Self.head), as: UTF8.self) : text, dialect: .sqlite).filter { !$0.isTrivia }
        // The last one can be cut.
        if isLong { tokens.removeLast(min(2, tokens.count)) }
        var cursor = Cursor(tokens: tokens[...])
        self = Self.read(&cursor)
    }

    private struct Cursor {
        var tokens: ArraySlice<SQLToken>

        var keyword: String? { tokens.first?.keyword }
        mutating func skip(_ words: String...) -> Bool {
            guard tokens.count >= words.count, zip(tokens, words).allSatisfy({ $0.keyword == $1 }) else { return false }
            tokens = tokens.dropFirst(words.count)
            return true
        }
        mutating func skip(symbol: String) -> Bool {
            guard tokens.first?.isSymbol(symbol) == true else { return false }
            tokens = tokens.dropFirst()
            return true
        }
        /// SQLite takes a string as a name too, and `sqlite3 .dump` writes them.
        mutating func name() -> String? {
            guard let token = tokens.first, let name = token.kind == .string ? Self.contents(of: token) : token.name(in: .sqlite) else { return nil }
            tokens = tokens.dropFirst()
            return name
        }
        /// The last part of `main.t`.
        mutating func qualifiedName() -> String? {
            guard let first = name() else { return nil }
            return skip(symbol: ".") ? name() : first
        }
        static func contents(of token: SQLToken) -> String? {
            guard token.defect == nil else { return nil }
            var bytes: [UInt8] = [], isPaired = false
            for byte in token.text.utf8.dropFirst().dropLast() {
                isPaired = byte == UInt8(ascii: "'") && !isPaired
                if !isPaired { bytes.append(byte) }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func read(_ cursor: inout Cursor) -> ScriptStatement {
        if cursor.skip(symbol: ".") {
            return .refused("“.\(cursor.keyword?.lowercased().printable ?? "")” is a command for the sqlite3 program, which is not used in a restore.")
        }
        let verb = cursor.keyword
        cursor.tokens = cursor.tokens.dropFirst()
        switch verb {
        case "BEGIN": return .begin
        case "COMMIT", "END": return .commit
        case "ROLLBACK":
            return .refused("The file undoes everything with ROLLBACK, which sqlite3 writes when it could not read the whole database. The dump is not complete.")
        case "PRAGMA": return readPragma(&cursor)
        case "CREATE": return readCreation(&cursor)
        case "INSERT", "REPLACE": return readInsertion(&cursor)
        case "DELETE":
            guard cursor.skip("FROM"), cursor.qualifiedName()?.folded == "sqlite_sequence", cursor.tokens.isEmpty else { return .other }
            return .leftOut
        default: return .other
        }
    }

    private static func readPragma(_ cursor: inout Cursor) -> ScriptStatement {
        // `writable_schema` is only there for the lines that are not run as they are. The schema is never written by hand.
        switch cursor.qualifiedName()?.folded {
        case "foreign_keys", "writable_schema", "defer_foreign_keys": .leftOut
        default: .other
        }
    }

    private static func readCreation(_ cursor: inout Cursor) -> ScriptStatement {
        _ = cursor.skip("UNIQUE") || cursor.skip("VIRTUAL")
        guard let kind = cursor.keyword.flatMap({ Kind(rawValue: $0.lowercased()) }) else { return .other }
        cursor.tokens = cursor.tokens.dropFirst()
        let isConditional = cursor.skip("IF", "NOT", "EXISTS")
        guard let name = cursor.qualifiedName() else { return .other }
        // SQLite makes it together with the first table that needs it, and nobody else can.
        if name.folded == "sqlite_sequence" { return isConditional ? .leftOut : .other }
        return .creation(kind, name: name)
    }

    private static func readInsertion(_ cursor: inout Cursor) -> ScriptStatement {
        if cursor.skip("OR") { cursor.tokens = cursor.tokens.dropFirst() }
        guard cursor.skip("INTO"), let table = cursor.qualifiedName() else { return .other }
        switch table.folded {
        case "sqlite_schema", "sqlite_master":
            return .refused("The dump has a virtual table, such as a full-text index, written by hand in the schema, which this app does not do. "
                + "Restore the file with sqlite3, or make the copy with \(AppIdentity.appName).")
        case "sqlite_sequence":
            guard cursor.skip("VALUES"), cursor.skip(symbol: "("), let token = cursor.tokens.first, token.kind == .string else { return .sequence(table: nil) }
            return .sequence(table: Cursor.contents(of: token))
        // Not every SQLite has these statistics, and ANALYZE makes them again.
        case "sqlite_stat3", "sqlite_stat4": return .leftOut
        case let name where name.hasPrefix("sqlite_"): return .other
        default:
            if cursor.skip(symbol: "("), cursor.name()?.folded == table.folded, cursor.skip(symbol: ")") { return .order(table: table) }
            return .insertion(table: table)
        }
    }
}
