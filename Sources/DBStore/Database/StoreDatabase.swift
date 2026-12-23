import DBCore
import Foundation
import SQLite3
import Synchronization

/// The SQLite file shared by `HistoryStore` and `SavedQueriesStore`. Only the user can read it.
public enum StoreDatabase {
    public static var defaultURL: URL { AppIdentity.supportDirectory.appending(path: "history.sqlite", directoryHint: .notDirectory) }

    /// The stores open the file one at a time, for two reasons. Closing any descriptor of a file drops the SQLite locks this process
    /// holds on it, so nobody may open the database between its creation and the `close` that follows. And SQLite does not wait
    /// when two connections change the journal of a new file at once: one of them would fail.
    private static let opening = Mutex(())

    static func open(at url: URL) throws -> SQLiteConnection { try opening.withLock { _ in try prepareAndOpen(url) } }

    private static func prepareAndOpen(_ url: URL) throws -> SQLiteConnection {
        let path = url.path(percentEncoded: false)
        try prepareFile(at: path, in: url.deletingLastPathComponent())
        let connection = try SQLiteConnection(path: path)
        // Checked before anything that writes, so that a file from a newer version stays as it was.
        try checkVersion(of: connection)
        try connection.run(script: """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA secure_delete = ON;
            PRAGMA trusted_schema = OFF;
            """)
        try migrate(connection)
        return connection
    }

    private static func prepareFile(at path: String, in folder: URL) throws {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw StoreError.file(error.localizedDescription)
        }
        let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        if descriptor >= 0 {
            close(descriptor)
        } else if errno != EEXIST {
            throw StoreError.file(String(cString: strerror(errno)))
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw StoreError.file("it is not a regular file of this user")
        }
        // SQLite gives new side files the permissions of the main one, but old ones may exist already.
        for file in [path, path + "-wal", path + "-shm"] where chmod(file, 0o600) != 0 && errno != ENOENT {
            throw StoreError.file(String(cString: strerror(errno)))
        }
    }

    // MARK: - Schema

    /// Index N upgrades version N to N + 1. Published entries never change.
    private static let migrations: [@Sendable (SQLiteConnection) throws -> Void] = [createSchema, addAnswers, addKinds, addFiles]

    @discardableResult
    private static func checkVersion(of connection: SQLiteConnection) throws -> Int {
        let version = try connection.query("PRAGMA user_version") { Int($0.integer(0)) }.first ?? 0
        guard version >= 0 else { throw StoreError.database("unknown schema version") }
        guard version <= migrations.count else { throw StoreError.newerSchema(version) }
        return version
    }

    private static func migrate(_ connection: SQLiteConnection) throws {
        guard try checkVersion(of: connection) < migrations.count else { return }
        try connection.transaction {
            // Another store may have migrated the file while this one waited for the lock.
            for migration in migrations.dropFirst(try checkVersion(of: connection)) { try migration(connection) }
            try connection.run(script: "PRAGMA user_version = \(migrations.count)")
        }
    }

    private static func createSchema(_ connection: SQLiteConnection) throws {
        try connection.run(script: """
            CREATE TABLE history (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                date REAL NOT NULL,
                connection_id TEXT,
                connection_name TEXT NOT NULL,
                engine TEXT,
                database_name TEXT,
                origin TEXT NOT NULL,
                statement TEXT NOT NULL,
                is_statement_complete INTEGER NOT NULL,
                status TEXT NOT NULL,
                duration REAL,
                row_count INTEGER,
                error_message TEXT,
                details BLOB
            );
            CREATE INDEX history_by_connection ON history(connection_id, seq);
            CREATE INDEX history_by_origin ON history(origin, seq);
            CREATE TABLE saved_queries (
                id TEXT PRIMARY KEY NOT NULL,
                connection_id TEXT,
                engine TEXT NOT NULL,
                name TEXT NOT NULL,
                text TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE INDEX saved_queries_by_connection ON saved_queries(connection_id);
            """)
        guard sqlite3_compileoption_used("ENABLE_FTS5") == 1 else { return }
        // Trigrams find any substring of three or more characters, which suits identifiers better than whole words.
        try connection.run(script: """
            CREATE VIRTUAL TABLE history_search USING fts5(
                statement, connection_name, database_name, content = 'history', content_rowid = 'seq', tokenize = 'trigram'
            );
            INSERT INTO history_search(history_search, rank) VALUES ('secure-delete', 1);
            CREATE TRIGGER history_search_insert AFTER INSERT ON history BEGIN
                INSERT INTO history_search(rowid, statement, connection_name, database_name)
                VALUES (new.seq, new.statement, new.connection_name, new.database_name);
            END;
            \(searchDeleteTrigger)
            """)
    }

    /// Before this, nothing told the denials of the user from the ones of the app, so all of them count as answers.
    private static func addAnswers(_ connection: SQLiteConnection) throws {
        try connection.run(script: """
            ALTER TABLE history ADD COLUMN was_answered INTEGER NOT NULL DEFAULT 1;
            UPDATE history SET was_answered = 0 WHERE origin = 'agent' AND status IN ('blocked', 'cancelled');
            CREATE INDEX history_by_ending ON history(origin, status, was_answered, seq);
            """)
    }

    private static func addKinds(_ connection: SQLiteConnection) throws {
        try connection.run(script: """
            ALTER TABLE history ADD COLUMN kind TEXT NOT NULL DEFAULT 'statement';
            UPDATE history SET kind = 'schemaRequest' WHERE origin = 'agent' AND (statement = 'Schema' OR statement LIKE 'Schema of %');
            """)
    }

    /// For the dumps and the restores. A version without them would offer their text as a statement, so it must not open the file.
    private static func addFiles(_ connection: SQLiteConnection) throws {
        try connection.run(script: """
            ALTER TABLE history ADD COLUMN file_path TEXT;
            ALTER TABLE history ADD COLUMN file_bytes INTEGER;
            """)
    }

    private static let searchDeleteTrigger = """
        CREATE TRIGGER history_search_delete AFTER DELETE ON history BEGIN
            INSERT INTO history_search(history_search, rowid, statement, connection_name, database_name)
            VALUES ('delete', old.seq, old.statement, old.connection_name, old.database_name);
        END;
        """

    /// Runs a deletion of many rows. Building the search index again is much faster than taking the rows out one by one.
    static func deleteInBulk(_ connection: SQLiteConnection, hasFullTextSearch: Bool, _ delete: () throws -> Void) throws {
        try connection.transaction {
            guard hasFullTextSearch else { return try delete() }
            try connection.run(script: "DROP TRIGGER history_search_delete")
            try delete()
            try connection.run(script: "INSERT INTO history_search(history_search) VALUES ('rebuild'); \(searchDeleteTrigger)")
        }
    }
}
