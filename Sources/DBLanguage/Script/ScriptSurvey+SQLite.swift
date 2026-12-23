import DBCore

// Dumps of SQLite, as `sqlite3 .dump`, this app, D1 and Turso write them. For a file of this Mac, SQLite itself looks at each statement again.

extension SQLScriptStatement {
    /// Why a restore must stop (DMP-10).
    var sqliteRefusal: String? {
        let outline = readings.main, subject = subject, words = outline.tokens
        if words.first?.isSymbol(".") == true {
            return "“.\(words.dropFirst().first?.text.forDisplay ?? "")” is a command for the sqlite3 program, which is not used in a restore."
        }
        if let name = subject.names.first(where: { $0.count > 1 && $0[0].lowercased() != "main" }) {
            return "\(subject.summary(of: name).forDisplay) is about another database, and a restore only changes its own."
        }
        if let function = (outline.calls + (subject.verb == "SELECT" ? subject.name : [])).first(where: { Self.forbiddenFunctions.contains($0.lowercased()) }) {
            return "The function \(function.forDisplay) is not allowed in a restore."
        }
        switch subject.verb {
        case "ATTACH", "DETACH": return "\(subject.verb) opens or closes another file, and a restore only changes its own database."
        case "VACUUM": return "VACUUM can write another file, and it does not work inside a transaction."
        case "ROLLBACK":
            return "The file undoes everything with ROLLBACK, which sqlite3 writes when it could not read the whole database. The dump is not complete."
        case "INSERT", "REPLACE", "UPDATE", "DELETE":
            guard let table = subject.name.last?.lowercased(), Self.schemaTables.contains(table) else { return nil }
            return """
                The dump has a virtual table, such as a full-text index, written by hand in the schema, which this app does not do. Restore the file with \
                sqlite3, or make the copy with \(AppIdentity.appName).
                """
        case "CREATE":
            guard subject.isVirtual, let using = words.firstIndex(where: { $0.keyword == "USING" }), let module = words[(using + 1)...].first else { return nil }
            let name = module.name(in: .sqlite) ?? module.quotedText
            return Self.modules.contains(name.lowercased()) ? nil : "It makes a virtual table of the kind “\(name.forDisplay)”, which can reach outside of the database."
        case "PRAGMA":
            guard let pragma = SQLitePragma(outline) else { return "This app cannot read what this PRAGMA does." }
            return pragma.isUsual || !pragma.hasValue ? nil : "PRAGMA \(pragma.name.forDisplay) changes a setting, which is not usual in a dump."
        default: return nil
        }
    }

    private static let forbiddenFunctions: Set = ["edit", "eval", "fts3_tokenizer", "load_extension", "readfile", "sqlite_log", "writefile"]
    private static let schemaTables: Set = ["sqlite_master", "sqlite_schema", "sqlite_temp_master", "sqlite_temp_schema"]
    private static let modules: Set = ["fts3", "fts4", "fts4aux", "fts5", "fts5vocab", "geopoly", "rtree", "rtree_i32"]
}

/// `PRAGMA main.user_version = 5`
private struct SQLitePragma {
    /// In lowercase.
    let name: String
    let hasValue: Bool

    init?(_ outline: StatementOutline) {
        var cursor = TokenCursor(outline, dialect: .sqlite)
        guard cursor.skip("PRAGMA"), let name = cursor.name().last else { return nil }
        self.name = name.lowercased()
        hasValue = cursor.current != nil
    }

    /// What the tools write in a dump: how to restore it, and two numbers that stay in the file.
    var isUsual: Bool { ["application_id", "defer_foreign_keys", "foreign_keys", "user_version", "writable_schema"].contains(name) }
}

extension ScriptSurvey {
    mutating func applySQLiteRules(to statement: Statement) {
        if hidesChanges(statement) { isDestructive = true }
        switch statement.verb {
        case "INSERT", "REPLACE":
            if statement.subject.replaces { isDestructive = true }
            if statement.outline.updatesOnConflict { noteChanges(statement) }
            noteQueries(statement)
            noteCalls(statement, except: Self.functionsOfValues)
        case "UPDATE": noteChanges(statement)
        case "CREATE":
            if statement.kind == "TABLE", !statement.subject.isVirtual { noteQueries(statement) }
            if statement.subject.isTemporary || !["INDEX", "TABLE", "TRIGGER", "VIEW"].contains(statement.kind) { note(statement, .unusual, "is not usual in a dump.") }
        case "DROP": isDestructive = true
        case "ALTER": if statement.outline.words.contains("DROP") { isDestructive = true }
        case "PRAGMA": if SQLitePragma(statement.outline)?.isUsual != true { noteUnusual(statement) }
        // `DELETE FROM sqlite_sequence` starts the counters over.
        case "DELETE" where statement.isOfSQLite: break
        case "DELETE":
            isDestructive = true
            noteUnusual(statement)
        case "ANALYZE", "BEGIN", "COMMIT", "END", "RELEASE", "SAVEPOINT": break
        default: noteUnusual(statement)
        }
    }

    /// How a dump writes a text with a line break, one that is not valid Unicode, and a number without end.
    private static let functionsOfValues: Set = ["CAST", "CHAR", "REPLACE", "UNISTR"]
}

extension ScriptSurvey.Statement {
    /// About a table that SQLite makes by itself, such as `sqlite_sequence`. No other one can have a name like these.
    var isOfSQLite: Bool { subject.name.last?.lowercased().hasPrefix("sqlite_") == true }
}
