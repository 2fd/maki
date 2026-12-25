import DBCore
import DBLanguage

/// What the user may do, from the lines of `SHOW GRANTS`. The lists of a server leave out what the user may not see without a word about
/// it, so this is the only way to know whether they are complete.
struct Grants {
    private struct Line {
        var isRevoke: Bool
        var privileges: Set<String>
        /// A pattern of `LIKE`. `nil` is every database.
        var database: String?
        /// `nil` is every table.
        var table: String?
    }

    private var lines: [Line] = []
    /// What everything together lets the user do, in all the server. `nil` when there may be more than the lines say.
    private(set) var access: UserAccess?

    /// Real accounts have much less.
    private static let maximumLines = 10_000, maximumLength = 1 << 16

    /// `nil` when there are too many to read them all: one of the last ones can take back what the first ones give.
    /// - Parameter activeRoles: how many roles the lines count.
    init?(_ texts: [String], activeRoles: Int = 0) {
        guard texts.count <= Self.maximumLines, texts.allSatisfy({ $0.utf8.count <= Self.maximumLength }) else { return nil }
        lines = texts.compactMap(Self.parse)
        access = Self.access(texts, activeRoles: activeRoles)
    }

    /// Whether one of `privileges` covers the whole database or, with `table`, that table.
    func allow(_ privileges: Set<String>, in database: String, table: String? = nil) -> Bool {
        let wanted = privileges.union(["ALL", "ALL PRIVILEGES"])
        let matching = lines.filter { line in
            !line.privileges.isDisjoint(with: wanted) && line.database.map { Self.matches(database, pattern: $0) } ?? true
        }
        return matching.contains { line in
            guard !line.isRevoke else { return false }
            guard line.database == nil else { return line.table == nil || line.table == table }
            // With `partial_revokes`, a privilege on everything can have exceptions.
            return !matching.contains(where: \.isRevoke)
        }
    }

    /// Whether it covers every database.
    func allowEverywhere(_ privilege: String) -> Bool {
        lines.contains { !$0.isRevoke && $0.database == nil && !$0.privileges.isDisjoint(with: [privilege, "ALL", "ALL PRIVILEGES"]) }
    }

    // MARK: In all the server

    /// They change nothing that others can see. Any other one, also of a server that this app does not know, counts as a change.
    private static let readPrivileges: Set = [
        "USAGE", "SELECT", "SHOW VIEW", "SHOW DATABASES", "PROCESS", "REFERENCES", "LOCK TABLES", "CREATE TEMPORARY TABLES", "REPLICATION CLIENT", "REPLICATION SLAVE",
        "BINLOG MONITOR", "REPLICA MONITOR", "SLAVE MONITOR", "SHOW CREATE ROUTINE",
    ]
    private static let administration: Set = ["ALL", "ALL PRIVILEGES", "SUPER", "CREATE USER"]

    private static func access(_ texts: [String], activeRoles: Int) -> UserAccess? {
        var access = UserAccess.readOnly, roles = 0, hasPrivileges = false
        for text in texts {
            let tokens = SQLLexer.tokenize(text, dialect: .mysql).filter { !$0.isTrivia }
            guard tokens.first?.keyword == "GRANT" else { continue }
            guard let on = tokens.firstIndex(where: { $0.keyword == "ON" }) else {
                // `` GRANT `reader`@`%`,`writer`@`%` TO `ana`@`%` ``
                roles += tokens.prefix { $0.keyword != "TO" }.count { $0.isSymbol(",") } + 1
                continue
            }
            hasPrivileges = true
            // Without the columns, which go between parentheses.
            var depth = 0, names = [""]
            for token in tokens[1..<on] {
                if token.isSymbol("(") { depth += 1 } else if token.isSymbol(")") { depth -= 1 } else if depth == 0 {
                    if token.isSymbol(",") { names.append("") } else { names[names.count - 1] += (names[names.count - 1].isEmpty ? "" : " ") + (token.keyword ?? "?") }
                }
            }
            let isEverywhere = tokens.count > on + 3 && tokens[on + 1].isSymbol("*") && tokens[on + 3].isSymbol("*")
            if isEverywhere, !administration.isDisjoint(with: names) { return .administrator }
            if !readPrivileges.isSuperset(of: names) { access = .readWrite }
        }
        guard hasPrivileges else { return nil }
        // Another role is one SET ROLE away.
        return access == .readOnly && roles > activeRoles ? nil : access
    }

    /// `` GRANT SELECT, SHOW VIEW ON `shop`.* TO `ana`@`%` ``. `nil` for roles, routines and what is granted column by column.
    private static func parse(_ text: String) -> Line? {
        let tokens = SQLLexer.tokenize(text, dialect: .mysql).filter { !$0.isTrivia }
        guard let verb = tokens.first?.keyword, verb == "GRANT" || verb == "REVOKE", let on = tokens.firstIndex(where: { $0.keyword == "ON" }) else { return nil }
        let names = tokens[1..<on].split { $0.isSymbol(",") }.filter { !$0.contains { $0.isSymbol("(") || $0.isSymbol(")") } }
        let privileges = Set(names.map { $0.compactMap(\.keyword).joined(separator: " ") })

        var target = tokens[(on + 1)...]
        if target.first?.keyword == "TABLE", target.dropFirst().first?.isSymbol(".") == false { target = target.dropFirst() }
        guard target.count >= 3 else { return nil }
        let parts = [target[target.startIndex], target[target.startIndex + 2]].map { $0.isSymbol("*") ? "" : $0.name(in: .mysql) }
        guard target[target.startIndex + 1].isSymbol("."), let database = parts[0], let table = parts[1] else { return nil }
        return Line(isRevoke: verb == "REVOKE", privileges: privileges, database: database.isEmpty ? nil : database, table: table.isEmpty ? nil : table)
    }

    /// `%` and `_` are wildcards in the database of a grant, unless they have a backslash before them.
    private static func matches(_ name: String, pattern: String) -> Bool {
        enum Piece: Equatable { case any, one, exactly(Unicode.Scalar) }
        var pieces: [Piece] = [], isEscaped = false
        for scalar in pattern.unicodeScalars {
            if scalar == "\\", !isEscaped { isEscaped = true; continue }
            let piece: Piece = isEscaped ? .exactly(scalar) : scalar == "%" ? .any : scalar == "_" ? .one : .exactly(scalar)
            if piece != .any || pieces.last != .any { pieces.append(piece) }
            isEscaped = false
        }
        // The positions of the pattern that the start of the name reaches.
        func skippingAny(_ positions: Set<Int>) -> Set<Int> { positions.union(positions.filter { $0 < pieces.count && pieces[$0] == .any }.map { $0 + 1 }) }
        var reached = skippingAny([0])
        for scalar in name.unicodeScalars {
            reached = skippingAny(Set(reached.compactMap { position in
                guard position < pieces.count else { return nil }
                switch pieces[position] {
                case .any: return position
                case .one: return position + 1
                case .exactly(let expected): return expected == scalar ? position + 1 : nil
                }
            }))
        }
        return reached.contains(pieces.count)
    }
}
