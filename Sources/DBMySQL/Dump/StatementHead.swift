import DBCore
import Foundation

/// What a statement of a file does and to what, with the place of each part. It reads as much of the statement as it needs to know that.
///
/// It is the second reading of each statement, besides the one of `SQLScriptStatement`: a restore refuses the ones where they differ.
struct StatementHead {
    /// In uppercase, and empty if there is nothing to run.
    private(set) var verb = ""
    /// Of object: `TABLE`, `VIEW`, `PROCEDURE`…
    private(set) var kind = ""
    /// The parts of the first name as they are written, quotes included.
    private(set) var name: [Data] = []
    /// The databases in the names of everything that it changes, without quotes, each with the first name that has it. What it only reads
    /// is not here, nor what the code of a routine does: a view or a foreign key can be about another database.
    private(set) var databases: [String: String] = [:]
    /// The tables that it changes the rows or the name of, or that it alters. Without their database.
    private(set) var changedTables: Set<String> = []
    private(set) var isTemporary = false
    /// `IF NOT EXISTS`
    private(set) var isConditional = false
    /// `DEFINER = account`
    private(set) var definer: Range<Int>?
    /// Of `CREATE DATABASE` and `ALTER DATABASE`.
    private(set) var defaults = DatabaseDefaults()
    /// The database gets something else than `defaults`.
    private(set) var hasOtherOptions = false

    /// The words before the name, if `SQLScriptStatement` has them too.
    private var title: String?
    private var versions: Set<Int>?
    private var dependsOnEscapes = false

    /// More databases than any statement has.
    private static let maximumDatabases = 16
    /// More tables than any statement of a dump changes.
    private static let maximumChangedTables = 1_000

    init(_ statement: Data, _ rules: StatementScanner.Rules = .init()) throws(UnreadableStatement) {
        var cursor = StatementCursor(statement, rules)
        try read(&cursor)
        guard !cursor.isUnclear else { throw UnreadableStatement() }
        (versions, dependsOnEscapes) = (cursor.versions, cursor.dependsOnEscapes)
    }

    /// The statement as each server reads it, with any `sql_mode`. The first one has all that some server runs.
    static func all(_ statement: Data, _ characterSet: ClientCharacterSet) throws(UnreadableStatement) -> [StatementHead] {
        let rules = StatementScanner.Rules(characterSet: characterSet), first = try StatementHead(statement, rules)
        // Almost all of them.
        if first.versions == nil, !first.dependsOnEscapes { return [first] }

        var heads = [first], known: Set = [rules], next = 0
        var servers = [rules.server], escapes = [rules.escapes], versions: Set<Int> = []
        while next < heads.count {
            // Another reading can go further, and find more comments and strings.
            if heads[next].dependsOnEscapes { escapes = StatementScanner.Escapes.allCases }
            if let more = heads[next].versions {
                versions.formUnion(more)
                guard versions.count <= StatementScanner.maximumVersions else { throw UnreadableStatement() }
                servers = [.any] + StatementScanner.Server.all(from: versions)
            }
            next += 1
            for server in servers {
                for escapes in escapes {
                    let rules = StatementScanner.Rules(server: server, escapes: escapes, characterSet: characterSet)
                    if known.insert(rules).inserted { heads.append(try StatementHead(statement, rules)) }
                }
            }
        }
        return heads
    }

    /// Whether what the other reading says, as in `DROP TABLE other.users`, is the same.
    func agrees(with summary: String) -> Bool {
        guard !verb.isEmpty else { return true }
        guard summary.prefix(while: { $0 != " " }) == verb else { return false }
        guard let title else { return true }
        // By bytes: a name can start with a character that joins the blank before it.
        return summary.utf8.starts(with: title.utf8) && summary.utf8.reversed().starts(with: " \(fullName)".utf8.reversed())
    }

    // MARK: Statements

    private mutating func read(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        guard let word = cursor.takeWord() else {
            // `(SELECT 1)`, or a comment that this server does not run.
            if cursor.isAtEnd || cursor.isAt("(") { return }
            throw UnreadableStatement()
        }
        verb = word
        // MariaDB: `x: BEGIN NOT ATOMIC DROP DATABASE other; END`
        guard !cursor.isAt(":") else { throw UnreadableStatement() }
        switch word {
        case "CREATE", "ALTER", "DROP": try readDefinition(&cursor)
        case "RENAME": try readRenames(&cursor)
        case "LOCK":
            if cursor.skip("INSTANCE") { return }
            guard cursor.skip(anyOf: ["TABLE", "TABLES"]) else { throw UnreadableStatement() }
            title = word
            try readList(&cursor)
        case "TRUNCATE":
            cursor.skip("TABLE")
            title = word
            try readName(&cursor)
        case "OPTIMIZE", "REPAIR", "CHECK", "CHECKSUM", "ANALYZE":
            cursor.skip(anyOf: ["LOCAL", "NO_WRITE_TO_BINLOG"])
            if cursor.skip(anyOf: ["TABLE", "TABLES", "VIEW"]) { return try readList(&cursor) }
            // MariaDB runs the statement that it analyzes.
            guard word == "ANALYZE" else { throw UnreadableStatement() }
            try readInner(&cursor)
        case "INSERT", "REPLACE", "UPDATE", "DELETE": try readRows(&cursor, word)
        case "LOAD":
            cursor.pass(to: ["TABLE"])
            guard cursor.skip("TABLE") else { throw UnreadableStatement() }
            title = word
            try readName(&cursor)
        case "USE", "CALL":
            title = word
            try readName(&cursor)
        case "WITH", "EXPLAIN", "DESCRIBE", "DESC": try readInner(&cursor)
        case "GRANT", "REVOKE": try readPrivileges(&cursor)
        case "SET":
            // MariaDB: `SET STATEMENT x = 1 FOR DROP DATABASE other`
            guard let next = cursor.token(), next.kind != .number, !cursor.isAt(anyOf: ["STATEMENT"]) else { throw UnreadableStatement() }
        case "BEGIN":
            // MariaDB: `BEGIN NOT ATOMIC DROP DATABASE other; END`, and the same for the next ones.
            cursor.skip("WORK")
            guard cursor.isAtEnd else { throw UnreadableStatement() }
        case _ where Self.verbsWithoutTables.contains(word): break
        // `PREPARE`, `EXECUTE IMMEDIATE`, `BINLOG`, `IF`, and what this app does not know: they can do anything to any database.
        default: throw UnreadableStatement()
        }
    }

    /// They change no table. The inspection warns about the ones that change the server, and `mysqldump` can write some of them.
    private static let verbsWithoutTables: Set = [
        "CHANGE", "COMMIT", "DO", "FLUSH", "HELP", "INSTALL", "RELEASE", "ROLLBACK", "SAVEPOINT", "SELECT", "SHOW", "START", "STOP", "TABLE", "UNINSTALL", "UNLOCK", "VALUES",
    ]

    private mutating func readRenames(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        if cursor.skip("USER") { return }
        guard cursor.skip(anyOf: ["TABLE", "TABLES"]) else { throw UnreadableStatement() }
        cursor.skip("IF", "EXISTS")
        repeat {
            try readName(&cursor)
            // MariaDB: `RENAME TABLE a WAIT 5 TO b`
            cursor.pass(to: ["TO"])
            guard cursor.skip("TO") else { throw UnreadableStatement() }
            try readName(&cursor)
            if !cursor.isAtEnd, !cursor.isAt(",") { throw UnreadableStatement() }
        } while cursor.skip(symbol: ",")
    }

    private mutating func readRows(_ cursor: inout StatementCursor, _ verb: String) throws(UnreadableStatement) {
        switch verb {
        case "INSERT", "REPLACE":
            while cursor.skip(anyOf: ["LOW_PRIORITY", "DELAYED", "HIGH_PRIORITY", "IGNORE", "INTO"]) {}
            title = title(verb)
            try readName(&cursor)
        default:
            title = title(verb)
            try readChangedTables(&cursor)
        }
    }

    /// Only for the statement itself, and not for one inside it.
    private func title(_ verb: String) -> String? { self.verb == verb ? verb : nil }

    /// `WITH a AS (…) DELETE FROM b`
    private mutating func readInner(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        // `EXPLAIN` alone runs nothing.
        let runs = ["WITH", "ANALYZE"].contains(verb) || cursor.isAt(anyOf: ["ANALYZE"])
        cursor.pass(to: ["SELECT", "INSERT", "REPLACE", "UPDATE", "DELETE", "TABLE", "VALUES"])
        guard let verb = cursor.takeWord() else {
            guard !runs else { throw UnreadableStatement() }
            return
        }
        guard ["INSERT", "REPLACE", "UPDATE", "DELETE"].contains(verb) else { return }
        try readRows(&cursor, verb)
    }

    /// `UPDATE a JOIN b ON … SET …`, `DELETE a, b FROM a JOIN b …`, `DELETE FROM a USING a JOIN b …`. Any of the tables can be one that it changes.
    private mutating func readChangedTables(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        while cursor.skip(anyOf: ["LOW_PRIORITY", "QUICK", "IGNORE"]) {}
        var isTableNext = true
        // `RETURNING` does not end them: only MariaDB reserves it, so for the others it can be an alias with more tables after it.
        while !cursor.isAtEnd, !cursor.isAt(anyOf: ["SET", "WHERE", "ORDER", "LIMIT"]) {
            // `UPDATE a USE INDEX FOR ORDER BY (i), other.b SET …`
            if cursor.skip("FOR", "ORDER", "BY") { continue }
            if cursor.skip(anyOf: ["FROM", "USING", "JOIN", "STRAIGHT_JOIN"]) || cursor.skip(symbol: ",") {
                isTableNext = true
            } else if !isTableNext {
                // An alias, a condition, or the end of a group of tables.
                cursor.pass()
            } else if cursor.skip(symbol: "(") {
                // `(a, b)` is a group of tables, and `(SELECT …)` is not a table.
                guard cursor.isAt(anyOf: ["SELECT", "WITH", "TABLE", "VALUES"]) else { continue }
                cursor.leaveGroup()
                isTableNext = false
            } else {
                try readName(&cursor)
                isTableNext = false
            }
        }
        guard !name.isEmpty else { throw UnreadableStatement() }
    }

    /// `` GRANT SELECT (id), INSERT ON TABLE `shop`.* TO ana ``. A role has no database.
    private mutating func readPrivileges(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        if cursor.skip("PROXY") { return }
        cursor.pass(to: ["ON", "TO", "FROM"])
        guard cursor.skip("ON") else { return }
        if !cursor.isAt(".", 1) { cursor.skip(anyOf: ["TABLE", "FUNCTION", "PROCEDURE", "LIBRARY", "PACKAGE"]) }
        if !cursor.isAt(".", 1) { cursor.skip("BODY") }
        // On everything. The inspection says that it changes the users.
        if cursor.isAt("*") { return }
        let parts = try cursor.takeName()
        guard parts.count > 1 else { return }
        // The name is a pattern of `LIKE`, where `my\_shop` is `my_shop`.
        let database = Self.unquoted(parts[0]).replacing("\\_", with: "_").replacing("\\%", with: "%")
        try add(database: database, of: Self.text(parts))
    }

    // MARK: Definitions

    /// Nothing of the database has these names.
    private static let kindsOfTheServer: Set = [
        "INSTANCE", "LOGFILE", "PLACEMENT", "PREPARE", "REFERENCE", "RESOURCE", "ROLE", "SERVER", "TABLESPACE", "UNDO", "USER",
    ]

    private mutating func readDefinition(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        let isPlain = !readModifiers(&cursor)
        guard let word = cursor.takeWord() else { throw UnreadableStatement() }
        kind = switch word {
        case "SCHEMA": "DATABASE"
        case "TABLES": "TABLE"
        case "PACKAGE" where cursor.skip("BODY"): "PACKAGE BODY"
        default: word
        }
        if Self.kindsOfTheServer.contains(kind) { return }
        isConditional = cursor.skip("IF", "NOT", "EXISTS")
        cursor.skip("IF", "EXISTS")
        if isPlain { title = "\(verb) \(kind == "PACKAGE BODY" ? kind : word)" }
        switch kind {
        case "DATABASE":
            // `ALTER DATABASE CHARACTER SET …` is about the database in use.
            if verb == "ALTER", cursor.isAtEnd || cursor.isAt(anyOf: Self.databaseOptions) { title = nil } else { try readName(&cursor) }
            if verb != "DROP" { readDefaults(&cursor) }
        case "TABLE":
            if verb == "DROP" { return try readList(&cursor) }
            try readName(&cursor)
            try readTableOptions(&cursor)
        case "VIEW", "SEQUENCE":
            if verb == "DROP" { try readList(&cursor) } else { try readName(&cursor) }
        case "INDEX", "TRIGGER":
            try readName(&cursor)
            if kind == "TRIGGER", verb != "CREATE" { return }
            cursor.pass(to: ["ON"])
            guard cursor.skip("ON") else { throw UnreadableStatement() }
            try readName(&cursor)
        case "EVENT":
            try readName(&cursor)
            guard verb == "ALTER" else { return }
            cursor.pass(to: ["RENAME", "DO"])
            if cursor.skip("RENAME", "TO") { try readName(&cursor) }
        case "PROCEDURE", "FUNCTION", "PACKAGE", "PACKAGE BODY", "LIBRARY": try readName(&cursor)
        default: throw UnreadableStatement()
        }
    }

    /// - Returns: Whether it has some that `SQLScriptStatement` does not know there.
    private mutating func readModifiers(_ cursor: inout StatementCursor) -> Bool {
        var hasUnusual = false
        while true {
            if let start = cursor.token()?.range.lowerBound, cursor.skip("DEFINER") {
                cursor.skip(symbol: "=")
                cursor.skipAccount()
                definer = start..<cursor.lastEnd
            } else if cursor.skip("TEMPORARY") {
                isTemporary = true
            } else if cursor.skip("ALGORITHM") {
                cursor.skip(symbol: "=")
                _ = cursor.takeWord()
            } else if cursor.skip("SQL", "SECURITY") {
                _ = cursor.takeWord()
            } else if cursor.skip(anyOf: ["EXTERNAL", "MATERIALIZED"]) || cursor.skip("JSON", "RELATIONAL", "DUALITY") {
                hasUnusual = true
            } else if !cursor.skip("OR", "REPLACE"), !cursor.skip(anyOf: ["AGGREGATE", "FULLTEXT", "IGNORE", "OFFLINE", "ONLINE", "SPATIAL", "UNIQUE", "VECTOR"]) {
                return hasUnusual
            }
            if verb != "CREATE" { hasUnusual = true }
        }
    }

    private mutating func readTableOptions(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        while !cursor.isAtEnd {
            if cursor.skip("UNION") {
                try readMergedTables(&cursor)
            } else if verb == "ALTER", cursor.skip("RENAME") {
                if cursor.skip(anyOf: ["COLUMN", "INDEX", "KEY"]) { continue }
                _ = cursor.skip(anyOf: ["TO", "AS"]) || cursor.skip(symbol: "=")
                try readName(&cursor)
            } else if verb == "ALTER", cursor.skip("TABLE") {
                // `EXCHANGE PARTITION p WITH TABLE b`, and in MariaDB `CONVERT TABLE b TO PARTITION p` and `CONVERT PARTITION p TO TABLE b`.
                try readName(&cursor)
            } else {
                cursor.pass()
            }
        }
    }

    /// `ENGINE=MERGE UNION=(a, b)`: what is written in the table goes to those ones. In a query, `UNION (SELECT …)`.
    private mutating func readMergedTables(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        cursor.skip(symbol: "=")
        guard cursor.skip(symbol: "(") else { return }
        // With anything else in the place of a name, it is a mistake for the server.
        if let first = cursor.token(), [.word, .number, .quotedName, .doubleQuoted].contains(first.kind), !cursor.isAt(anyOf: ["SELECT", "WITH", "TABLE", "VALUES"]) {
            repeat { try readName(&cursor) } while cursor.skip(symbol: ",")
        }
        cursor.leaveGroup()
    }

    private static let databaseOptions: Set = ["DEFAULT", "CHARACTER", "CHARSET", "COLLATE", "ENCRYPTION", "READ", "COMMENT", "UPGRADE"]

    private mutating func readDefaults(_ cursor: inout StatementCursor) {
        var characterSet: String?, collation: String?
        while !cursor.isAtEnd {
            cursor.skip("DEFAULT")
            if cursor.skip("CHARACTER", "SET") || cursor.skip("CHARSET") {
                cursor.skip(symbol: "=")
                characterSet = cursor.takeSetting()
                hasOtherOptions = hasOtherOptions || characterSet == nil
            } else if cursor.skip("COLLATE") {
                cursor.skip(symbol: "=")
                collation = cursor.takeSetting()
                hasOtherOptions = hasOtherOptions || collation == nil
            } else {
                hasOtherOptions = true
                cursor.advance()
            }
        }
        defaults = DatabaseDefaults(characterSet: characterSet, collation: collation)
    }

    // MARK: Names

    /// A name of something that the statement changes.
    private mutating func readName(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        var parts = try cursor.takeName()
        // `DELETE a.* FROM a JOIN b …`
        if parts.last == StatementCursor.all { parts.removeLast() }
        if name.isEmpty { name = parts }
        if Self.verbsThatChangeTables.contains(verb), let table = parts.last {
            guard changedTables.count < Self.maximumChangedTables else { throw UnreadableStatement() }
            changedTables.insert(Self.unquoted(table))
        }
        if parts.count > 1 { try add(database: Self.unquoted(parts[0]), of: Self.text(parts)) }
    }

    private static let verbsThatChangeTables: Set = ["ALTER", "ANALYZE", "DELETE", "EXPLAIN", "INSERT", "LOAD", "RENAME", "REPLACE", "UPDATE", "WITH"]

    /// `a, b`, also with something after each one, as in `a AS x READ, b WRITE`.
    private mutating func readList(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        repeat {
            try readName(&cursor)
            while !cursor.isAtEnd, !cursor.isAt(",") { cursor.pass() }
        } while cursor.skip(symbol: ",")
    }

    private mutating func add(database: String, of name: String) throws(UnreadableStatement) {
        guard databases[database] == nil else { return }
        guard databases.count < Self.maximumDatabases else { throw UnreadableStatement() }
        databases[database] = name
    }

    /// The last part of the name, without quotes.
    var lastName: String? { name.last.map(Self.unquoted) }
    /// `shop.users`
    var fullName: String { Self.text(name) }
    /// The database in the name of an object that belongs to one.
    var qualifier: String? { name.count > 1 ? Self.unquoted(name[0]) : nil }

    /// The table or view that the statement creates or fills. For MariaDB, a sequence is a table.
    var relation: String? {
        let isRelation = switch verb {
        case "CREATE": ["TABLE", "VIEW", "SEQUENCE"].contains(kind)
        default: fills
        }
        return isRelation && !name.isEmpty ? fullName : nil
    }

    var fills: Bool { ["INSERT", "REPLACE", "LOAD"].contains(verb) }

    private static func text(_ name: [Data]) -> String { name.map(unquoted).joined(separator: ".") }

    private static func unquoted(_ name: Data) -> String {
        guard let mark = name.first, mark == UInt8(ascii: "`") || mark == UInt8(ascii: "\"") else { return String(decoding: name, as: UTF8.self) }
        var isPair = false
        return String(decoding: name.dropFirst().dropLast().filter { byte in
            isPair = byte == mark && !isPair
            return !isPair
        }, as: UTF8.self)
    }
}
