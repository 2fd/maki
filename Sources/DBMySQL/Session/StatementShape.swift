import DBCore
import DBLanguage

/// What the driver needs to know about a statement before sending it. Deciding what agents may run is the work of `DBPolicy`.
struct StatementShape {
    /// Certainly has no effects, so it can be stopped at any point.
    let isRead: Bool
    /// May switch the database or change session variables that this driver depends on.
    let mayChangeSession: Bool
    /// `SHOW WARNINGS` and `SHOW ERRORS`, which must not be followed by another `SHOW WARNINGS`.
    let showsDiagnostics: Bool
    /// Why a read-only session refuses it without asking the server (RO-3). The transaction does not stop statements such as
    /// `KILL`, `SET GLOBAL` or `SELECT … INTO OUTFILE`.
    let readOnlyViolation: String?

    private static let readCommands: Set = ["SELECT", "WITH", "VALUES", "TABLE", "SHOW", "DESCRIBE", "DESC", "EXPLAIN"]
    private static let sessionCommands: Set = ["USE", "SET", "CALL", "EXECUTE", "DROP"]
    /// Words that give a statement effects wherever they appear.
    private static let effects: Set = ["INTO", "INSERT", "UPDATE", "DELETE", "LOCK", "SHARE"]

    /// Built-in names that can come before a parenthesis. Any other one may be a stored function that writes.
    private static let builtIn = Set((Vocabulary.functions(for: .sql(.mysql)) + Vocabulary.keywords(for: .sql(.mysql)) + ["sleep", "benchmark"])
        .map { $0.uppercased() })

    init(_ sql: String) {
        let tokens = SQLLexer.tokenize(sql, dialect: .mysql).filter { !$0.isTrivia }
        let command = tokens.first { !$0.isSymbol("(") }?.keyword
        let isClear = tokens.allSatisfy { $0.defect == nil && $0.kind != .executableComment }

        var hasEffects = false, writesSomewhere = false, callsUnknown = false
        for (index, token) in tokens.enumerated() {
            let isAfterDot = index > 0 && tokens[index - 1].isSymbol(".")
            let isCall = index + 1 < tokens.count && tokens[index + 1].isSymbol("(")
            if let word = token.keyword, !isAfterDot {
                hasEffects = hasEffects || Self.effects.contains(word)
                writesSomewhere = writesSomewhere || word == "INTO"
                callsUnknown = callsUnknown || (isCall && !Self.builtIn.contains(word) && !word.hasPrefix("ST_"))
            } else if isCall, token.kind == .word || token.kind == .quotedIdentifier {
                callsUnknown = true
            }
        }

        let isReadCommand = command.map(Self.readCommands.contains) ?? false
        isRead = isReadCommand && isClear && !hasEffects && !callsUnknown
        mayChangeSession = command.map(Self.sessionCommands.contains) ?? true
        showsDiagnostics = command == "SHOW" && tokens.contains { $0.keyword == "WARNINGS" || $0.keyword == "ERRORS" }
        readOnlyViolation = if !isReadCommand {
            "This session is read-only: it runs SELECT, SHOW, DESCRIBE and EXPLAIN."
        } else if writesSomewhere {
            "This session is read-only and the statement writes its result with INTO."
        } else if !isClear || tokens.contains(where: { $0.isSymbol(";") }) {
            "This session is read-only and part of the statement cannot be read with certainty."
        } else {
            nil
        }
    }
}

/// The lexer reads text as a server without `ANSI_QUOTES` and `NO_BACKSLASH_ESCAPES` does (RO-4). With them, a quote would end
/// elsewhere, and the pieces of a script and the literals of an edit would mean something else.
enum SQLMode {
    /// `ANSI` and the names of other products are shorthands that turn `ANSI_QUOTES` on again.
    private static let incompatible: Set = ["ANSI_QUOTES", "NO_BACKSLASH_ESCAPES", "ANSI", "DB2", "MAXDB", "MSSQL", "ORACLE", "POSTGRESQL"]

    private static func names(_ mode: String) -> [String] {
        mode.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }.filter { !$0.isEmpty }
    }

    static func isCompatible(_ mode: String) -> Bool { incompatible.isDisjoint(with: names(mode)) }

    /// The closest mode that the lexer understands.
    static func compatible(_ mode: String) -> String { names(mode).filter { !incompatible.contains($0) }.joined(separator: ",") }

    /// Whether a value that does not fit is an error. Otherwise the server stores something close to it and only warns.
    static func isStrict(_ mode: String) -> Bool { !Set(names(mode)).isDisjoint(with: ["STRICT_TRANS_TABLES", "STRICT_ALL_TABLES"]) }

    static func strict(_ mode: String) -> String { (names(mode) + ["STRICT_TRANS_TABLES"]).joined(separator: ",") }

    /// The same on every server, except for a rule that decides which queries are valid and never how they are read.
    static func readOnly(server mode: String) -> String {
        (["STRICT_TRANS_TABLES", "ERROR_FOR_DIVISION_BY_ZERO", "NO_ENGINE_SUBSTITUTION"] + names(mode).filter { $0 == "ONLY_FULL_GROUP_BY" })
            .joined(separator: ",")
    }
}

/// MySQL says `… near 'FORM users' at line 2`, without a position.
enum SyntaxErrorLocator {
    /// UTF-16 offset in the statement.
    static func position(in statement: String, message: String) -> Int? {
        guard let match = message.firstMatch(of: /near '(.*)' at line (\d+)$/.dotMatchesNewlines()), let line = Int(match.2), line > 0 else { return nil }
        guard !match.1.isEmpty else { return statement.utf16.count }
        let units = Array(statement.utf16), needle = Array(match.1.utf16)
        guard needle.count <= 256 else { return nil } // servers quote 80 characters
        let lineStart = line == 1 ? 0 : units.indices.lazy.filter { units[$0] == 0x0A }.dropFirst(line - 2).first.map { $0 + 1 }
        guard let lineStart, needle.count <= units.count - lineStart else { return nil }
        // The text is a long tail of the statement, so the first match is the place.
        return (lineStart...(units.count - needle.count)).first { units[$0] == needle[0] && units[$0..<($0 + needle.count)].elementsEqual(needle) }
    }
}
