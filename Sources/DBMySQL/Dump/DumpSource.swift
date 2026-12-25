import DBCore
import Foundation

/// Asks the server what a database has and how it is defined. Everything runs in the transaction of the dump.
struct DumpSource {
    struct Relation {
        let name: String
        let kind: ObjectDefinition.Kind
        /// `nil` when the server does not say.
        let engine: String?
        /// MariaDB keeps the rows that were changed or deleted.
        let isVersioned: Bool
    }

    struct Code {
        let kind: ObjectDefinition.Kind
        let name: String
        /// Of a trigger.
        var table: String?
    }

    struct Column {
        let name: String
        let type: String
        let isGenerated: Bool

        /// The text of a `FLOAT` has 6 digits, and as a `DOUBLE` it has all.
        var expression: String {
            SQLDialect.mysql.quotedIdentifier(name) + (type.hasPrefix("float") || type.hasPrefix("double") ? " * 1e0" : "")
        }
        /// The types of MariaDB that it sends as text, and that read bytes in another way.
        var isAlwaysText: Bool { ["uuid", "inet4", "inet6"].contains(type) }
    }

    let session: MySQLSession
    let database: String
    let isMariaDB: Bool

    // MARK: Queries

    func query(_ sql: String) async throws -> StatementResult {
        guard let result = try await session.send(sql, .introspection).first else { throw WireReader.malformed }
        guard result.truncation == nil else { throw DBError.unsupported("The database has too many objects for this app to copy it.") }
        return result
    }

    private func rows(_ sql: String, columns: Int) async throws -> [ResultRow] {
        let rows = try await query(sql).rows
        guard rows.allSatisfy({ $0.count >= columns }) else { throw WireReader.malformed }
        return rows
    }

    /// For what some servers do not have, and the dump can go on without.
    @discardableResult
    func attempt(_ sql: String) async throws -> StatementResult? {
        do { return try await query(sql) } catch DBError.server { return nil }
    }

    // MARK: Lists

    /// Tables, views and sequences, and the names of what this app does not know.
    func relations() async throws -> (known: [Relation], unknown: [String]) {
        var known: [Relation] = [], unknown: [String] = []
        let sql = "SELECT TABLE_NAME, TABLE_TYPE, ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME"
        for row in try await rows(sql, columns: 3) {
            guard let name = row[0].text, let type = row[1].text else { throw WireReader.malformed }
            let kind: ObjectDefinition.Kind? = switch type {
            case "BASE TABLE", "SYSTEM VERSIONED": .table
            case "VIEW": .view
            case "SEQUENCE": .sequence
            default: nil
            }
            guard let kind else { unknown.append(name); continue }
            known.append(Relation(name: name, kind: kind, engine: row[2].text, isVersioned: type == "SYSTEM VERSIONED"))
        }
        return (known, unknown)
    }

    /// When each table was created or altered, by the bytes of its name. A table that takes the place of another one brings its own time.
    /// Without the ones that the server says nothing about.
    func creationTimes() async throws -> [[UInt8]: String] {
        var times: [[UInt8]: String] = [:]
        for row in try await rows("SELECT TABLE_NAME, CREATE_TIME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()", columns: 2) {
            guard let name = row[0].text else { throw WireReader.malformed }
            if !row[1].isNull { times[Array(name.utf8)] = row[1].text }
        }
        return times
    }

    /// Engines that take part in transactions, in uppercase. `nil` when the server does not say.
    func transactionalEngines() async throws -> Set<String>? {
        guard let result = try await attempt("SELECT ENGINE, TRANSACTIONS FROM information_schema.ENGINES") else { return nil }
        return Set(result.rows.compactMap { $0.count == 2 && $0[1].text == "YES" ? $0[0].text?.uppercased() : nil })
    }

    /// In the order in which they act.
    func triggers() async throws -> [Code] {
        let sql = """
            SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE() \
            ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER
            """
        return try await rows(sql, columns: 2).map { row in
            guard let name = row[0].text, let table = row[1].text else { throw WireReader.malformed }
            return Code(kind: .trigger, name: name, table: table)
        }
    }

    /// - Returns: Also the names of the ones of a kind that this app does not know.
    func routines() async throws -> (known: [Code], unknown: [String]) {
        var known: [Code] = [], unknown: [String] = []
        let sql = "SELECT ROUTINE_NAME, ROUTINE_TYPE FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() ORDER BY ROUTINE_TYPE, ROUTINE_NAME"
        for row in try await rows(sql, columns: 2) {
            guard let name = row[0].text, let type = row[1].text else { throw WireReader.malformed }
            if let kind = ObjectDefinition.Kind(rawValue: type) { known.append(Code(kind: kind, name: name)) } else { unknown.append(name) }
        }
        return (known, unknown)
    }

    /// What the routines of MySQL 9.2 and later can import. Other servers do not have the list.
    func libraries() async throws -> [String] {
        let list = try await attempt("SELECT LIBRARY_NAME FROM information_schema.LIBRARIES WHERE LIBRARY_SCHEMA = DATABASE() ORDER BY LIBRARY_NAME")
        return list?.rows.compactMap { $0.first?.text } ?? []
    }

    func events() async throws -> [Code] {
        try await rows("SELECT EVENT_NAME FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE() ORDER BY EVENT_NAME", columns: 1).map { row in
            guard let name = row[0].text else { throw WireReader.malformed }
            return Code(kind: .event, name: name)
        }
    }

    // MARK: One object

    /// - Returns: `nil` when the user may not see the definition.
    func definition(of kind: ObjectDefinition.Kind, _ name: String) async throws -> ObjectDefinition? {
        try ObjectDefinition(kind, name, in: database, try await query("SHOW CREATE \(kind.rawValue) \(SQLDialect.mysql.quotedIdentifier(name))"))
    }

    /// The ones that the user may use: the server leaves out the rest without a word about it.
    func columns(of name: String) async throws -> [Column] {
        try await rows("SHOW FIELDS FROM \(SQLDialect.mysql.quotedIdentifier(name))", columns: 6).map { row in
            guard let name = row[0].text, let type = row[1].text?.lowercased() else { throw WireReader.malformed }
            // `DEFAULT_GENERATED` only means that the default is an expression.
            let words = Set((row[5].text ?? "").uppercased().split { !$0.isLetter && $0 != "_" })
            return Column(name: name, type: type, isGenerated: !words.isDisjoint(with: ["VIRTUAL", "STORED", "PERSISTENT"]))
        }
    }

    // MARK: Privileges

    /// Of the user, and of the roles in use. `nil` when the server does not say.
    func grants() async throws -> Grants? {
        func lines(_ sql: String) async throws -> [String]? { try await attempt(sql)?.rows.compactMap { $0.first?.text } }
        if isMariaDB {
            // Without a role, the second one is an error.
            guard let own = try await lines("SHOW GRANTS") else { return nil }
            let role = try await lines("SHOW GRANTS FOR CURRENT_ROLE")
            return Grants(own + (role ?? []), activeRoles: role == nil ? 0 : 1)
        }
        // MySQL 5.7 has no roles.
        if let roles = try await attempt("SELECT CURRENT_ROLE()")?.rows.first?.first?.text, Self.isListOfRoles(roles),
           let all = try await lines("SHOW GRANTS FOR CURRENT_USER() USING \(roles)") { return Grants(all, activeRoles: roles.count { $0 == "," } + 1) }
        return try await lines("SHOW GRANTS").flatMap { Grants($0) }
    }

    /// `` `reader`@`%`,`writer`@`%` ``. It goes in a statement as it is, so it cannot be anything else.
    private static func isListOfRoles(_ text: String) -> Bool {
        guard text.utf8.count < 1 << 16 else { return false }
        let tokens = StatementCode(text).tokens
        return tokens.count >= 2 && tokens.allSatisfy { token in
            token.token.defect == nil && (token.token.kind == .quotedIdentifier || token.token.kind == .variable || token.isSymbol(","))
        }
    }
}
