import DBCore

extension ScriptSurvey {
    mutating func applyMySQLRules(to statement: Statement) {
        let words = statement.outline.words
        if hidesChanges(statement) { isDestructive = true }
        if !Self.keepsTransaction.contains(statement.verb) { block(statement) }
        if words.contains("OUTFILE") || words.contains("DUMPFILE") { note(statement, .files, "writes a file in the server.") }
        if Self.namesObjects.contains(statement.verb), let name = statement.subject.names.first(where: { $0.count > 1 }) {
            add("\(statement.subject.summary(of: name).forDisplay) names the database, which can be another one than the one of the restore.", about: .databases, statement)
        }
        if !Self.isStored(statement.kind) {
            for name in statement.outline.names.databases.values.sorted() {
                note(statement, .databases, "uses \(name.forDisplay), which is in a database that can be another one than the one of the restore.")
            }
        }
        switch statement.verb {
        case "SET": noteMySQLSetting(statement)
        case "INSERT":
            noteQueries(statement)
            noteCalls(statement)
            if statement.outline.updatesOnConflict { noteChanges(statement) }
        case "UPDATE": noteChanges(statement)
        case "REPLACE":
            isDestructive = true
            noteQueries(statement)
            noteCalls(statement)
        case "CREATE", "ALTER", "DROP": noteDefinition(statement)
        case "TRUNCATE": isDestructive = true
        case "ANALYZE" where Self.analyzesStatement(statement.outline):
            if statement.outline.tokens.contains(where: { $0.keyword == "REPLACE" }) { isDestructive = true }
            noteUnusual(statement)
        case "BEGIN" where statement.outline.tokens.dropFirst().first?.keyword == "NOT":
            // MariaDB: `BEGIN NOT ATOMIC …` can do anything.
            isDestructive = true
            note(statement, .code, "runs a block of code.")
        case "LOCK", "UNLOCK", "ANALYZE", "COMMIT", "BEGIN": break
        case "START" where statement.outline.tokens.dropFirst().first?.keyword == "TRANSACTION": break
        case "USE": noteDatabase(statement)
        case "GRANT", "REVOKE": note(statement, .users, "changes the users of the server.")
        case "RENAME" where statement.outline.tokens.dropFirst().first?.keyword == "USER": note(statement, .users, "changes the users of the server.")
        case "RENAME" where statement.kind == "TABLE": isDestructive = true
        case "LOAD":
            // `INFILE '…' REPLACE INTO TABLE`
            if statement.outline.tokens.prefix(while: { $0.keyword != "TABLE" }).contains(where: { $0.keyword == "REPLACE" }) { isDestructive = true }
            if !statement.outline.readsLocalFile { note(statement, .files, "reads a file of the server.") }
            noteCalls(statement)
        case "BINLOG", "CHANGE", "CLONE", "FLUSH", "INSTALL", "KILL", "PURGE", "RESET", "RESTART", "SHUTDOWN", "START", "STOP", "UNINSTALL":
            note(statement, .settings, "changes the server, not only a database.")
        // Only MariaDB has this one, and with sequences. For any other server, it is a function that somebody created.
        case "SELECT" where statement.subject.name.map({ $0.lowercased() }) == ["setval"] && statement.outline.calls.isEmpty && hasSequence && !code.hasRoutine("setval"): break
        default:
            if statement.verb == "DELETE" { isDestructive = true }
            if !words.contains("OUTFILE"), !words.contains("DUMPFILE") { noteUnusual(statement) }
        }
    }

    /// MariaDB: `ANALYZE FORMAT=JSON DELETE FROM a` deletes the rows, and `ANALYZE TABLE a` is only about its statistics.
    static func analyzesStatement(_ outline: StatementOutline) -> Bool {
        let next = outline.tokens.dropFirst().first?.keyword
        return next.map { !["LOCAL", "NO_WRITE_TO_BINLOG", "TABLE", "TABLES"].contains($0) } ?? false
    }

    /// Its text stays in the server, and nothing runs it when it is created.
    static func isStored(_ kind: String) -> Bool { ["EVENT", "FUNCTION", "PACKAGE", "PACKAGE BODY", "PROCEDURE", "TRIGGER", "VIEW"].contains(kind) }

    /// Anything else commits what was before it.
    private static let keepsTransaction: Set = ["CALL", "DELETE", "DO", "INSERT", "LOAD", "REPLACE", "SELECT", "SET", "UPDATE", "USE", "VALUES", "WITH"]
    private static let namesObjects: Set = ["ALTER", "CREATE", "DELETE", "DROP", "INSERT", "LOAD", "LOCK", "RENAME", "REPLACE", "TRUNCATE", "UPDATE"]

    private mutating func noteDefinition(_ statement: Statement) {
        let isAlter = statement.verb == "ALTER"
        if statement.verb == "DROP" || (statement.kind == "TABLE" && statement.subject.replaces)
            || (isAlter && !statement.outline.words.isDisjoint(with: ["DROP", "TRUNCATE"])) { isDestructive = true }
        switch statement.kind {
        case "TABLE" where statement.verb == "CREATE": noteQueries(statement)
        case "EVENT" where isAlter, "FUNCTION" where isAlter, "PROCEDURE" where isAlter: note(statement, .unusual, "is not usual in a dump.")
        case "TABLE", "VIEW", "TRIGGER", "PROCEDURE", "EVENT", "INDEX", "SEQUENCE", "PACKAGE", "PACKAGE BODY": break
        case "FUNCTION":
            if statement.outline.words.contains("SONAME") { note(statement, .languages, "loads a library into the server.") }
        case "DATABASE", "SCHEMA": noteDatabase(statement)
        case "USER", "ROLE": note(statement, .users, "changes the users of the server.")
        case "TABLESPACE", "UNDO", "LOGFILE GROUP", "RESOURCE GROUP", "INSTANCE", "SERVER": note(statement, .settings, "changes the server, not only a database.")
        default: note(statement, .unusual, "is not usual in a dump.")
        }
    }

    private mutating func noteMySQLSetting(_ statement: Statement) {
        let first = statement.outline.tokens.dropFirst().first?.keyword
        if ["PASSWORD", "ROLE", "DEFAULT"].contains(first) { return note(statement, .users, "changes the users of the server.") }
        let changes = SettingChange.all(in: statement.outline, dialect: .mysql)
        if changes.isEmpty { return note(statement, .unusual, "is not usual in a dump.") }
        for change in changes where change.scope != .variable {
            let name = change.name.forDisplay
            if change.scope == .global {
                note(statement, .settings, "\(name) changes the settings of the server.")
            } else if change.name == "autocommit" {
                block(statement)
            } else if change.name == "sql_log_bin" {
                note(statement, .settings, "\(name) hides the restore from the replicas of the server.")
            } else if quoting.unclearSettings.contains(change.name) {
                note(statement, .reading, "\(name) uses an expression, so this app may not read the rest of the file as the server does.")
            } else if !Self.usualVariables.contains(change.name) {
                note(statement, .unusual, "\(name) is not usual in a dump.")
            }
        }
        if statement.outline.isTruncated { note(statement, .reading, "has more settings than this app reads.") }
        if statement.outline.words.contains("SELECT") { note(statement, .code, "saves the result of a query.") }
        // To change `sql_mode`.
        noteCalls(statement, except: ["CONCAT", "REPLACE"])
    }

    private static let usualVariables: Set = [
        "character_set_client", "character_set_connection", "character_set_database", "character_set_results", "collation_connection", "collation_database",
        "foreign_key_checks", "sql_mode", "sql_notes", "time_zone", "unique_checks",
    ]
}
