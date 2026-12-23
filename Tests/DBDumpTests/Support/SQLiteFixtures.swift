import DBCore
import Foundation
import SQLite3
import System
import Testing
@testable import DBDump
@testable import DBSQLite

/// Files of SQLite in a folder of the test, made without any code of the app.
final class SQLiteFolder: Sendable {
    let folder: ScratchFolder
    init() throws { folder = try ScratchFolder() }

    func path(_ name: String) -> String { "\(folder.path)/\(name)" }
    var url: URL { URL(filePath: folder.path, directoryHint: .isDirectory) }
    var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() } }

    @discardableResult
    func run(_ sql: String, in name: String) throws -> [String] {
        var handle: OpaquePointer?, texts: [String] = []
        defer { sqlite3_close_v2(handle) }
        try #require(sqlite3_open(path(name), &handle) == SQLITE_OK)
        try withUnsafeMutablePointer(to: &texts) { texts in
            let status = sqlite3_exec(handle, sql, { texts, count, values, _ in
                let cells = (0..<Int(count)).map { values?[$0].map { String(cString: $0) } ?? "NULL" }
                texts?.assumingMemoryBound(to: [String].self).pointee.append(cells.joined(separator: "|"))
                return 0
            }, texts, nil)
            try #require(status == SQLITE_OK, "\(String(cString: sqlite3_errmsg(handle)))")
        }
        return texts
    }

    func content(of name: String) throws -> Data { try Data(contentsOf: URL(filePath: path(name))) }
    func config(_ name: String) -> ConnectionConfig { ConnectionConfig(name: "Test", engine: .sqlite, service: .file(SQLiteFile(path: path(name)))) }

    static let shop = """
        CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, photo BLOB);
        INSERT INTO users VALUES (1, 'Ana; O''Hara 🦆', X'00FF'), (9007199254740993, 'Bob', NULL);
        CREATE VIEW names AS SELECT name FROM users;
        CREATE TRIGGER quiet AFTER INSERT ON users WHEN new.id < 0 BEGIN DELETE FROM users WHERE id = new.id; END;
        """
    static let rows = "SELECT id, name, quote(photo) FROM users ORDER BY id"
}

/// The driver of SQLite with its private copies in the folder of the test, the only one that a sandbox may let us write.
struct SQLiteSessions: SessionProviding {
    let folder: SQLiteFolder
    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        guard case .file(let file) = config.endpoint else { throw DBError.cancelled }
        var tuning = SQLiteSession.Tuning()
        tuning.temporaryFolder = folder.url
        return try await SQLiteSession.open(file, purpose: purpose, connectTimeout: .seconds(5), tuning: tuning)
    }
}
