import SQLite3

/// The SQLite of macOS, which has the last word about how a text is read.
final class RealSQLite {
    private var database: OpaquePointer?

    init(_ schema: String = "") {
        sqlite3_open_v2(":memory:", &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_MEMORY | SQLITE_OPEN_NOMUTEX, nil)
        precondition(sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK)
    }
    deinit { sqlite3_close_v2(database) }

    /// How it read the first statement of a text.
    struct Reading {
        /// UTF-8 offset where the statement ends, with its semicolon.
        var end: Int
        var columns: [String]
        /// Of the first row, by columns. `nil` for NULL.
        var values: [[UInt8]?]
    }

    /// `nil` if SQLite does not accept the text.
    func read(_ text: String) -> Reading? {
        var bytes = Array(text.utf8CString)
        return bytes.withUnsafeMutableBufferPointer { buffer -> Reading? in
            var statement: OpaquePointer?, tail: UnsafePointer<CChar>?
            guard let start = buffer.baseAddress, sqlite3_prepare_v2(database, start, Int32(buffer.count), &statement, &tail) == SQLITE_OK, let statement, let tail else { return nil }
            defer { sqlite3_finalize(statement) }
            let columns = 0..<sqlite3_column_count(statement)
            let hasRow = sqlite3_step(statement) == SQLITE_ROW
            let values = columns.map { column -> [UInt8]? in
                guard hasRow, sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
                guard let blob = sqlite3_column_blob(statement, column) else { return [] }
                return Array(UnsafeRawBufferPointer(start: blob, count: Int(sqlite3_column_bytes(statement, column))))
            }
            return Reading(end: tail - UnsafePointer(start), columns: columns.map { String(cString: sqlite3_column_name(statement, $0)) }, values: values)
        }
    }
}
