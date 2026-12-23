import DBCore

extension ScriptSurvey {
    mutating func applyPostgresRules(to statement: Statement) {
        let words = statement.outline.words
        if hidesChanges(statement) { isDestructive = true }
        switch statement.verb {
        case "SET": notePostgresSetting(statement)
        case "SELECT": notePostgresCall(statement)
        case "INSERT":
            noteQueries(statement)
            noteCalls(statement)
            if statement.outline.updatesOnConflict { noteChanges(statement) }
        case "UPDATE", "MERGE": noteChanges(statement)
        case "COPY":
            noteCopy(statement)
            noteCalls(statement)
        case "CREATE": noteCreate(statement)
        case "ALTER": noteAlter(statement)
        case "DROP":
            isDestructive = true
            notePostgresGlobal(statement)
            if ["DATABASE", "TABLESPACE"].contains(statement.kind) || words.contains("CONCURRENTLY") { block(statement) }
        case "COMMENT", "SECURITY": notePostgresGlobal(statement)
        case "GRANT", "REVOKE":
            // Without `ON`, it is about who belongs to a role.
            if !statement.outline.tokens.contains(where: { $0.keyword == "ON" }) { note(statement, .users, "changes the users of the server.") }
        case "TRUNCATE": isDestructive = true
        case "REFRESH", "ANALYZE": break
        case "DO":
            let language = statement.outline.languages.first?.identifier
            if let language, !isTrusted(language) {
                note(statement, .languages, "runs a block of code in \(language.forDisplay), which can do anything on the server.")
            } else {
                note(statement, .code, "runs a block of code.")
            }
        case "BEGIN", "START", "COMMIT", "END", "ABORT": block(statement)
        case "ROLLBACK":
            if !statement.outline.tokens.contains(where: { $0.keyword == "TO" }) { block(statement) }
        case "SAVEPOINT", "RELEASE": break
        case "REASSIGN": note(statement, .users, "changes the users of the server.")
        case "VACUUM", "REINDEX", "CLUSTER", "DISCARD", "PREPARE":
            // Some of their forms work inside a transaction, but no dump has them.
            block(statement)
            note(statement, .unusual, "is not usual in a dump.")
        default:
            if statement.verb == "DELETE" { isDestructive = true }
            noteUnusual(statement)
        }
    }

    // MARK: Definitions

    private mutating func noteCreate(_ statement: Statement) {
        notePostgresGlobal(statement)
        if statement.outline.words.contains("CONCURRENTLY") { block(statement) }
        switch statement.kind {
        case "DATABASE", "TABLESPACE": block(statement)
        case "TABLE": noteQueries(statement)
        case "FUNCTION", "PROCEDURE", "EXTENSION":
            let isExtension = statement.kind == "EXTENSION"
            let languages = isExtension ? statement.subject.name.filter { $0.hasPrefix("pl") } : statement.outline.languages.map(\.identifier)
            for language in languages where !isTrusted(language) {
                note(statement, .languages, "uses the language \(language.forDisplay), which can do anything on the server.")
            }
        case "SUBSCRIPTION": note(statement, .servers, "connects the server to another one.")
        case let kind where !Self.usualKinds.contains(kind) && !Self.globalKinds.contains(kind): note(statement, .unusual, "is not usual in a dump.")
        default: break
        }
    }

    private mutating func noteAlter(_ statement: Statement) {
        notePostgresGlobal(statement)
        if statement.kind == "SYSTEM" {
            block(statement)
            note(statement, .settings, "changes the settings of the server.")
        } else if statement.kind == "TABLE", statement.outline.words.contains("DROP") {
            isDestructive = true
        }
        if statement.outline.words.contains("CONCURRENTLY") { block(statement) }
    }

    /// What does not belong to one database.
    private mutating func notePostgresGlobal(_ statement: Statement) {
        switch statement.kind {
        case "ROLE", "USER", "GROUP", "OWNED": note(statement, .users, "changes the users of the server.")
        case "DATABASE": noteDatabase(statement)
        case "TABLESPACE": note(statement, .settings, "changes the storage of the server.")
        default: break
        }
    }

    private static let globalKinds: Set = ["ROLE", "USER", "GROUP", "DATABASE", "TABLESPACE"]
    private static let usualKinds: Set = [
        "ACCESS METHOD", "AGGREGATE", "CAST", "COLLATION", "CONVERSION", "DOMAIN", "EVENT TRIGGER", "FOREIGN DATA WRAPPER", "INDEX", "LANGUAGE",
        "MATERIALIZED VIEW", "FOREIGN TABLE", "OPERATOR", "OPERATOR CLASS", "OPERATOR FAMILY", "POLICY", "PUBLICATION", "RULE", "SCHEMA", "SEQUENCE", "SERVER",
        "STATISTICS", "TEXT SEARCH CONFIGURATION", "TEXT SEARCH DICTIONARY", "TEXT SEARCH PARSER", "TEXT SEARCH TEMPLATE", "TRANSFORM", "TRIGGER",
        "TYPE", "USER MAPPING", "VIEW",
    ]

    /// The languages that keep a function inside the database. By convention, an untrusted one ends in `u`.
    private func isTrusted(_ language: String) -> Bool {
        ["sql", "plpgsql", "plperl", "pltcl", "plv8", "plcoffee", "plls", "plrust", "pljs", "java"].contains(language)
    }

    // MARK: Data and settings

    private mutating func noteCopy(_ statement: Statement) {
        guard let target = CopyTarget(statement.outline), target.place != .program else { return }
        if target.place == .serverFile {
            note(statement, .files, target.isInput ? "reads a file of the server." : "writes a file in the server.")
        } else if !target.isInput {
            note(statement, .code, "reads data instead of restoring it.")
        }
    }

    private mutating func notePostgresSetting(_ statement: Statement) {
        guard let change = SettingChange.all(in: statement.outline, dialect: .postgres).first else {
            let words = statement.outline.tokens.compactMap(\.keyword)
            let isUser = words.contains("ROLE") || words.contains("AUTHORIZATION")
            return note(statement, isUser ? .users : .unusual, isUser ? "makes the rest of the file run as another user." : "is not usual in a dump.")
        }
        if change.name == "client_encoding", let encoding = change.text, !["utf8", "utf-8", "unicode"].contains(encoding.lowercased()) {
            note(statement, .reading, "client_encoding says that the text is in \(encoding.forDisplay), but this app reads it as UTF-8.")
        } else if change.name == "role" || change.name == "session_authorization" {
            note(statement, .users, "makes the rest of the file run as another user.")
        } else if !Self.usualSettings.contains(change.name) {
            note(statement, .unusual, "\(change.name.forDisplay) is not usual in a dump.")
        }
    }

    private static let usualSettings: Set = [
        "check_function_bodies", "client_encoding", "client_min_messages", "default_table_access_method", "default_tablespace", "default_with_oids",
        "escape_string_warning", "idle_in_transaction_session_timeout", "lock_timeout", "row_security", "search_path", "standard_conforming_strings",
        "statement_timeout", "transaction_timeout", "xmloption",
    ]

    /// `pg_dump` moves sequences, fills large objects and restores statistics with a `SELECT` of one function and only literals.
    private mutating func notePostgresCall(_ statement: Statement) {
        let outline = statement.outline, name = statement.subject.name
        guard outline.groups == 1, name.count == 2, name.first == "pg_catalog", let function = name.last, Self.usualFunctions.contains(function),
              outline.tokens.last?.isSymbol(")") == true || function == "lo_unlink" else { return noteUnusual(statement) }
        if function == "lo_unlink" { isDestructive = true }
        if function == "set_config", outline.firstArgument?.literalText != "search_path" { note(statement, .settings, "changes a setting that is not usual in a dump.") }
    }

    private static let usualFunctions: Set = [
        "lo_close", "lo_create", "lo_open", "lo_unlink", "lowrite", "pg_restore_attribute_stats", "pg_restore_extended_stats", "pg_restore_relation_stats",
        "set_config", "setval",
    ]
}

extension SQLToken {
    /// A language can be a name or a string.
    fileprivate var identifier: String { kind == .string ? literalText.lowercased() : name(in: .postgres) ?? text }
}
