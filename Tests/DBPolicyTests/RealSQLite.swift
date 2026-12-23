import DBCore
import SQLite3

/// The SQLite of macOS, to compare what the policy allows with what the statement does.
final class RealSQLite {
    private var database: OpaquePointer?
    fileprivate var actions: [String] = []

    static let schema = """
        CREATE TABLE t (a INTEGER PRIMARY KEY, b TEXT, c); INSERT INTO t VALUES (1, 'x', '{"k": [1, 2]}'), (2, 'y', NULL);
        CREATE TABLE users (id INT PRIMARY KEY, name TEXT NOT NULL, "order" INT, "into" TEXT) WITHOUT ROWID; INSERT INTO users VALUES (1, 'Ada', 5, 'z');
        CREATE TABLE [select] ("from" ANY) STRICT; CREATE INDEX i ON t (b); CREATE VIEW v AS SELECT a FROM t;
        CREATE TABLE child (t INTEGER REFERENCES t (a));
        CREATE VIRTUAL TABLE docs USING fts5(body); INSERT INTO docs VALUES ('hello world');
        CREATE VIRTUAL TABLE old USING fts4(body); INSERT INTO old VALUES ('hello world');
        """

    init() {
        sqlite3_open_v2(":memory:", &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_MEMORY | SQLITE_OPEN_NOMUTEX, nil)
        precondition(sqlite3_exec(database, Self.schema, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
        sqlite3_set_authorizer(database, { context, action, first, second, _, _ in
            guard let context else { return SQLITE_DENY }
            let texts = [first, second].map { $0.map { String(cString: $0) } ?? "" }
            Unmanaged<RealSQLite>.fromOpaque(context).takeUnretainedValue().actions.append("\(action) \(texts[0]) \(texts[1])".lowercased())
            return SQLITE_OK
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    deinit { sqlite3_close_v2(database) }

    struct Run {
        var isReadOnly: Bool
        /// The codes of the authorizer that are not of a read, with their names.
        var effects: [String]
        var error: String?
    }

    /// `nil` if SQLite cannot prepare the statement.
    func run(_ text: String) -> Run? {
        actions = []
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, text, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        var result = Run(isReadOnly: sqlite3_stmt_readonly(statement) != 0, effects: [])
        var code = sqlite3_step(statement), rows = 0
        while code == SQLITE_ROW, rows < 10_000 { (code, rows) = (sqlite3_step(statement), rows + 1) }
        if code != SQLITE_DONE, code != SQLITE_ROW { result.error = String(cString: sqlite3_errmsg(database)) }
        // 20 and 21 read, 33 is a recursive query, and 31 is a function: the text of a trigger or a writing statement has none of these alone.
        result.effects = actions.filter { action in !["20 ", "21 ", "33 ", "31 ", "19 "].contains { action.hasPrefix($0) } }
        result.effects += actions.filter { action in Self.forbidden.contains { action.hasPrefix("31  \($0)") } || action.hasPrefix("20 sqlite_dbpage") }
        // FTS5 asks for this one by itself.
        result.effects += actions.filter { action in action != "19 data_version " && Self.changes.contains { action.hasPrefix("19 \($0) ") } }
        return result
    }

    private static let forbidden = ["load_extension", "fts3_tokenizer", "optimize", "sqlite_log", "eval", "readfile", "writefile", "edit"]
    private static let changes = ["optimize", "journal_mode", "wal_checkpoint", "incremental_vacuum", "writable_schema", "database_list", "key", "rekey", "shrink_memory"]

    /// Everything that a statement could leave changed.
    func state() -> [String] {
        ["SELECT group_concat(quote(sql) || name || rootpage) FROM sqlite_schema", "SELECT group_concat(quote(a) || quote(b) || quote(c)) FROM t", "SELECT group_concat(quote(name)) FROM users",
         "SELECT group_concat(hex(block)) FROM docs_data", "SELECT group_concat(quote(root)) FROM old_segdir", "SELECT total_changes()"].map(value)
            + ["application_id", "auto_vacuum", "automatic_index", "busy_timeout", "cache_size", "cache_spill", "cell_size_check", "checkpoint_fullfsync", "data_version", "defer_foreign_keys",
               "encoding", "foreign_keys", "freelist_count", "fullfsync", "ignore_check_constraints", "journal_mode", "journal_size_limit", "legacy_alter_table", "locking_mode", "max_page_count", "page_size",
               "query_only", "recursive_triggers", "reverse_unordered_selects", "schema_version", "secure_delete", "synchronous", "temp_store", "threads", "trusted_schema", "user_version", "writable_schema"].map { value("PRAGMA \($0)") }
    }

    private func value(_ text: String) -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, text, -1, &statement, nil) == SQLITE_OK else { return "\(text): \(String(cString: sqlite3_errmsg(database)))" }
        defer { sqlite3_finalize(statement) }
        return "\(text): " + (sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "" : "")
    }
}
