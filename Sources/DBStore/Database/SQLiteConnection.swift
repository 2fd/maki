import Foundation
import SQLite3

public enum StoreError: Error, Sendable, Hashable {
    /// The file was created by a newer version of the app.
    case newerSchema(Int)
    case file(String)
    case database(String)
}

extension StoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .newerSchema: "The history was saved by a newer version of the app. Update it to open it."
        case .file(let reason): "The history file cannot be used: \(reason)"
        case .database(let reason): "The history cannot be read or written: \(reason)"
        }
    }
}

enum SQLiteValue {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    init(_ value: String?) { self = value.map(Self.text) ?? .null }
    init(_ value: Double?) { self = value.map(Self.real) ?? .null }
    init(_ value: Int?) { self = value.map { .integer(Int64($0)) } ?? .null }
    init(_ value: Data?) { self = value.map(Self.blob) ?? .null }
    init(_ value: UUID?) { self = value.map { .text($0.uuidString) } ?? .null }
}

/// A thin wrapper over one SQLite handle. Not thread safe: each store actor owns its own.
final class SQLiteConnection {
    private static let patience: Int32 = 5_000
    /// Shorter, because nothing is lost by emptying the log later.
    private static let discardPatience: Int32 = 1_000

    private let handle: OpaquePointer
    /// Whether the log still has something that was deleted.
    private var owesDiscard = false

    init(path: String) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_EXRESCODE, nil)
        guard status == SQLITE_OK, let handle else {
            defer { sqlite3_close_v2(handle) }
            throw StoreError.database(String(cString: sqlite3_errstr(status)))
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, Self.patience)
    }

    deinit { sqlite3_close_v2(handle) }

    /// Runs trusted SQL without parameters; it may hold several statements.
    func run(script: String) throws {
        guard sqlite3_exec(handle, script, nil, nil, nil) == SQLITE_OK else { throw lastError }
    }

    func run(_ sql: String, _ values: [SQLiteValue] = []) throws { _ = try query(sql, values) { _ in } }

    func query<T>(_ sql: String, _ values: [SQLiteValue] = [], _ transform: (SQLiteRow) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastError }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() { try bind(value, at: Int32(offset + 1), in: statement) }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try transform(SQLiteRow(statement: statement)))
            case SQLITE_DONE: return rows
            default: throw lastError
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run(script: "BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run(script: "COMMIT")
            return result
        } catch {
            // SQLite rolls back by itself after some errors; then this fails and there is nothing left to undo.
            try? run(script: "ROLLBACK")
            throw error
        }
    }

    /// Empties the write-ahead log, which keeps old pages: what was just deleted would still be readable in the file.
    ///
    /// Another connection in the middle of a transaction can prevent it, and that is not an error. `finishDiscardingLog` tries again.
    func discardLog() throws { try discardLog(waiting: Self.discardPatience) }

    private func discardLog(waiting patience: Int32) throws {
        sqlite3_busy_timeout(handle, patience)
        defer { sqlite3_busy_timeout(handle, Self.patience) }
        owesDiscard = true
        owesDiscard = try query("PRAGMA wal_checkpoint(TRUNCATE)") { $0.integer(0) != 0 }.contains(true)
    }

    /// Does what `discardLog` could not do, if it is possible now. It never waits.
    func finishDiscardingLog() {
        if owesDiscard { try? discardLog(waiting: 0) }
    }

    // `sqlite3_errmsg` describes SQL written in this module, never the bound values.
    private var lastError: StoreError { .database(String(cString: sqlite3_errmsg(handle))) }

    private func bind(_ value: SQLiteValue, at index: Int32, in statement: OpaquePointer) throws {
        // SQLITE_TRANSIENT: SQLite copies the bytes before the call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let status: Int32 = switch value {
        case .null: sqlite3_bind_null(statement, index)
        case .integer(let number): sqlite3_bind_int64(statement, index, number)
        case .real(let number): sqlite3_bind_double(statement, index, number)
        case .text(let text):
            text.withCString { sqlite3_bind_text64(statement, index, $0, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8)) }
        case .blob(let data) where data.isEmpty: sqlite3_bind_zeroblob(statement, index, 0)
        case .blob(let data):
            data.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient) }
        }
        guard status == SQLITE_OK else { throw lastError }
    }
}

/// The current row of a query. Valid only inside the closure that receives it.
struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    func real(_ column: Int32) -> Double? { isNull(column) ? nil : sqlite3_column_double(statement, column) }
    func int(_ column: Int32) -> Int? { isNull(column) ? nil : Int(sqlite3_column_int64(statement, column)) }

    func text(_ column: Int32) -> String? {
        // Asking for the text first makes SQLite convert the value, so that the length is the one of the text.
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    }

    func blob(_ column: Int32) -> Data? {
        guard !isNull(column) else { return nil }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}
