import DBCore
import SQLite3

/// Decides what a statement can do while SQLite prepares it, which is before it has any effect: some PRAGMAs act without being run. There is one
/// for each connection and it only changes of mode, because installing another one makes SQLite prepare every statement again.
///
/// It belongs to the thread of its connection.
final class StatementGuard {
    enum Mode {
        /// Statements of the app itself.
        case app
        /// Only reads (LITE-2).
        case readOnly
        /// A person who can write. SQLite gets what they typed.
        case person
        /// An agent that can write in the file of the connection, and in no other.
        case agent
        /// The statements of an SQL file, which can only change the database of the restore (DMP-10).
        case restore
    }

    /// What the statement that was just prepared does.
    struct Findings {
        /// Why it was refused, for people.
        var refusal: String?
        /// It puts, changes or takes away rows by itself, and not to define something.
        var changesRows = false
        var definesSomething = false
    }

    var mode = Mode.app
    /// `PRAGMA database_list` gives the path of the file, which an agent does not know (D7).
    var hidesPaths = false
    private(set) var findings = Findings()

    func begin() { findings = Findings() }

    /// The connection must live less than the guard.
    func install(in handle: OpaquePointer) -> Bool {
        sqlite3_set_authorizer(handle, { context, action, first, second, _, trigger in
            guard let context else { return SQLITE_DENY }
            func text(_ pointer: UnsafePointer<CChar>?) -> String? { pointer.map { String(cString: $0) } }
            return Unmanaged<StatementGuard>.fromOpaque(context).takeUnretainedValue()
                .answer(to: action, text(first), text(second), isInTrigger: trigger != nil)
        }, Unmanaged.passUnretained(self).toOpaque()) == SQLITE_OK
    }

    // MARK: Rules

    private func answer(to action: Int32, _ first: String?, _ second: String?, isInTrigger: Bool) -> Int32 {
        note(action, first, isInTrigger: isInTrigger)
        guard let refusal = refusal(of: action, first, second) else { return SQLITE_OK }
        findings.refusal = findings.refusal ?? refusal
        return SQLITE_DENY
    }

    private func note(_ action: Int32, _ first: String?, isInTrigger: Bool) {
        switch action {
        case SQLITE_INSERT, SQLITE_UPDATE, SQLITE_DELETE:
            if !isInTrigger, first?.folded != "sqlite_master", first?.folded != "sqlite_temp_master" { findings.changesRows = true }
        case SQLITE_SELECT, SQLITE_READ, SQLITE_FUNCTION, SQLITE_RECURSIVE, SQLITE_PRAGMA, SQLITE_TRANSACTION, SQLITE_SAVEPOINT, SQLITE_ATTACH, SQLITE_DETACH: break
        default: findings.definesSomething = true
        }
    }

    private func refusal(of action: Int32, _ first: String?, _ second: String?) -> String? {
        guard mode != .app else { return nil }
        // They take a pointer as a value, or write in the log of the process.
        if action == SQLITE_FUNCTION, let name = second?.folded, Self.forbiddenFunctions.contains(name) { return "The function \(name) is not allowed." }
        // The key of an encrypted file would be in the history.
        if action == SQLITE_PRAGMA, let name = first?.folded, Self.keyPragmas.contains(name) { return "This app does not open encrypted files." }
        return switch mode {
        case .app, .person: nil
        case .readOnly: refusalOfRead(action, first, second)
        case .agent: refusalOfAgent(action, first, second)
        case .restore: refusalOfRestore(action, first, second)
        }
    }

    private func refusalOfRead(_ action: Int32, _ first: String?, _ second: String?) -> String? {
        switch action {
        case SQLITE_SELECT, SQLITE_FUNCTION, SQLITE_RECURSIVE: return nil
        case SQLITE_READ:
            // Raw pages have the rows that were deleted, and those of every table.
            guard let table = first?.folded, Self.rawTables.contains(table) else { return nil }
            return "\(table) shows the raw pages of the file, with rows that were deleted. It cannot be read here."
        case SQLITE_PRAGMA: return refusalOfPragma(first?.folded ?? "", value: second)
        case SQLITE_ATTACH, SQLITE_DETACH: return "This session is read-only, so it cannot open other files with ATTACH or VACUUM INTO."
        case SQLITE_TRANSACTION, SQLITE_SAVEPOINT: return "This session is read-only, and it already puts each statement in a transaction of its own."
        default: return "This session is read-only, and the statement changes the database."
        }
    }

    private func refusalOfPragma(_ name: String, value: String?) -> String? {
        if hidesPaths, name == "database_list" { return "PRAGMA database_list shows where the file is, which agents do not see." }
        if Self.queryPragmas.contains(name) || (value == nil && Self.settingPragmas.contains(name)) { return nil }
        return Self.settingPragmas.contains(name) ? "This session is read-only, so it cannot change the setting \(name)." : "This session is read-only, and PRAGMA \(name.printable) may change something."
    }

    /// Any other file is one that the agent may not be allowed to reach by itself (D11). `VACUUM` attaches a file without a name.
    private func refusalOfAgent(_ action: Int32, _ first: String?, _ second: String?) -> String? {
        switch action {
        case SQLITE_ATTACH where first != "": "An agent cannot open or write other files with ATTACH or VACUUM INTO."
        case SQLITE_READ: refusalOfRead(action, first, second)
        case SQLITE_PRAGMA where second != nil && Self.memoryPragmas.contains(first?.folded ?? ""): "PRAGMA \(first?.printable ?? "") with a value is not for agents: it can take all the memory of this Mac."
        case SQLITE_PRAGMA: Self.filePragmas.contains(first?.folded ?? "") || first?.folded == "database_list" ? "PRAGMA \(first?.printable ?? "") is not for agents." : nil
        default: nil
        }
    }

    private func refusalOfRestore(_ action: Int32, _ first: String?, _ second: String?) -> String? {
        switch action {
        case SQLITE_ATTACH, SQLITE_DETACH: return "It opens another file, and a restore only changes its own database."
        case SQLITE_TRANSACTION, SQLITE_SAVEPOINT: return "It starts or ends a transaction, and a restore is only one."
        case SQLITE_CREATE_TEMP_TABLE, SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_VIEW, SQLITE_CREATE_TEMP_TRIGGER,
             SQLITE_DROP_TEMP_TABLE, SQLITE_DROP_TEMP_INDEX, SQLITE_DROP_TEMP_VIEW, SQLITE_DROP_TEMP_TRIGGER:
            return "It has something temporary, which a dump never has."
        case SQLITE_CREATE_VTABLE:
            guard let module = second?.folded, Self.knownModules.contains(module) else { return "It makes a virtual table of the kind “\((second ?? "").printable)”, which is not usual in a dump." }
            return nil
        case SQLITE_READ: return refusalOfRead(action, first, second)
        case SQLITE_PRAGMA:
            let name = first?.folded ?? ""
            if Self.restoredPragmas.contains(name) { return nil }
            return refusalOfPragma(name, value: second) == nil ? nil : "It changes the setting \(name.printable), which is not usual in a dump."
        default: return nil
        }
    }

    // MARK: Names

    private static let forbiddenFunctions: Set = ["fts3_tokenizer", "load_extension", "sqlite_log"]
    private static let rawTables: Set = ["sqlite_dbpage", "sqlite_dbdata", "sqlite_dbptr"]
    private static let keyPragmas: Set = ["key", "rekey", "hexkey", "hexrekey", "textkey", "textrekey"]
    private static let knownModules: Set = ["fts3", "fts4", "fts5", "fts5vocab", "fts4aux", "rtree", "rtree_i32", "geopoly"]
    /// They choose a file, or where SQLite puts its own.
    private static let filePragmas: Set = ["temp_store_directory", "data_store_directory", "lock_proxy_file"]
    /// They put in memory what SQLite keeps in files.
    private static let memoryPragmas: Set = ["temp_store", "cache_size", "cache_spill", "mmap_size"]
    /// What `sqlite3 .dump` and its users write, and which stays in the database.
    private static let restoredPragmas: Set = ["user_version", "application_id"]

    /// They only read, and what is in their parentheses is what they read.
    private static let queryPragmas: Set = [
        "collation_list", "compile_options", "data_version", "database_list", "foreign_key_check", "foreign_key_list", "freelist_count", "function_list",
        "index_info", "index_list", "index_xinfo", "integrity_check", "module_list", "page_count", "pragma_list", "quick_check", "table_info", "table_list",
        "table_xinfo",
    ]
    /// Without a value, they tell the one that they have.
    private static let settingPragmas: Set = [
        "analysis_limit", "application_id", "auto_vacuum", "automatic_index", "busy_timeout", "cache_size", "cache_spill", "cell_size_check",
        "checkpoint_fullfsync", "defer_foreign_keys", "encoding", "foreign_keys", "fullfsync", "hard_heap_limit", "ignore_check_constraints", "journal_mode",
        "journal_size_limit", "legacy_alter_table", "locking_mode", "max_page_count", "mmap_size", "page_size", "query_only", "read_uncommitted",
        "recursive_triggers", "reverse_unordered_selects", "schema_version", "secure_delete", "soft_heap_limit", "synchronous", "temp_store", "threads",
        "trusted_schema", "user_version", "wal_autocheckpoint", "writable_schema",
    ]
}
