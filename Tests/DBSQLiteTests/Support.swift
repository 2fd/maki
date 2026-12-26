import CSQLiteShim
import DBCore
import Foundation
import SQLite3
import Synchronization
import System
import Testing
@testable import DBSQLite

/// A folder of one test. It goes away with the last one that uses it.
final class Folder: Sendable {
    let url: URL
    init() throws {
        // Foundation does not look at it, and in a sandbox only this one can be used.
        let parent = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        url = parent.appending(path: "sqlite-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path())
        try? FileManager.default.removeItem(at: url)
    }

    func path(_ name: String) -> String { url.appending(path: name).path(percentEncoded: false) }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted() }

    /// Without replacing the file in one step, which the sandbox of the tests does not allow.
    func write(_ data: Data, to name: String) throws -> String {
        try data.write(to: url.appending(path: name))
        return path(name)
    }
}

/// The app that owns the file: a connection of its own, without any of the rules of this app.
final class OtherApp {
    let pointer: OpaquePointer

    init(_ path: String, _ sql: String = "") throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let handle else { throw DBError.file("The other app cannot open the file: \(status)") }
        pointer = handle
        // As the SQLite of most apps: the one of macOS has it on.
        csqlite_db_config(handle, SQLITE_DBCONFIG_DEFENSIVE, 0, nil)
        try run(sql)
    }
    deinit { sqlite3_close_v2(pointer) }

    func run(_ sql: String) throws {
        guard sqlite3_exec(pointer, sql, nil, nil, nil) == SQLITE_OK else { throw DBError.server(ServerError(message: String(cString: sqlite3_errmsg(pointer)))) }
    }

    /// Each value as `quote` writes it, so that its class can be seen.
    func values(_ table: String, _ columns: String..., order: String = "rowid") throws -> [String] {
        try texts("SELECT \(columns.map { "quote(\($0))" }.joined(separator: " || '|' || ")) FROM \(table) ORDER BY \(order)")
    }

    func texts(_ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(pointer, sql, -1, &statement, nil) == SQLITE_OK else { throw DBError.server(ServerError(message: String(cString: sqlite3_errmsg(pointer)))) }
        defer { sqlite3_finalize(statement) }
        var texts: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: texts.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL")
            case SQLITE_DONE: return texts
            default: throw DBError.server(ServerError(message: String(cString: sqlite3_errmsg(pointer))))
            }
        }
    }
}

/// A file with the tables that `sql` makes, already closed.
func makeFile(_ folder: Folder, _ sql: String, name: String = "shop.db") throws -> String {
    let path = folder.path(name)
    _ = try OtherApp(path, sql)
    return path
}

func open(_ path: String, _ purpose: SessionPurpose = .interactive(readOnly: false), isReadOnly: Bool = false, isImmutable: Bool = false,
          tuning: SQLiteSession.Tuning = .init()) async throws -> SQLiteSession {
    try await SQLiteSession.open(SQLiteFile(path: path, isReadOnly: isReadOnly, isImmutable: isImmutable), purpose: purpose, connectTimeout: .seconds(5), tuning: tuning)
}

extension SQLiteSession.Tuning {
    init(patience: Duration) { self.init(); self.patience = patience }
}

extension DatabaseSession {
    func one(_ sql: String, rowLimit: Int? = nil, timeout: Duration? = nil) async throws -> ResultSet {
        try #require(try await execute(sql, options: ExecuteOptions(rowLimit: rowLimit, timeout: timeout)).last)
    }
    func value(_ sql: String) async throws -> DBValue { try #require(try await one(sql).rows.first?.first) }
}

/// Starts a statement and returns once SQLite works on it, so that there is something to cancel: a cancellation that comes before stops nothing.
func start(_ sql: String, _ session: SQLiteSession, timeout: Duration? = nil) async throws -> Task<[ResultSet], any Error> {
    let isWorking = Atomic(false), limit = ContinuousClock.now + .seconds(60)
    session.interruption.observe { isWorking.store(true, ordering: .relaxed) }
    defer { session.interruption.observe(nil) }
    let work = Task { try await session.execute(sql, options: ExecuteOptions(timeout: timeout)) }
    while !isWorking.load(ordering: .relaxed), .now < limit { try await Task.sleep(for: .milliseconds(1)) }
    let hasStarted = isWorking.load(ordering: .relaxed)
    try #require(hasStarted, "the statement did not start")
    return work
}

/// Cancels a task from inside of its own work, at the point that the test chooses. From outside, a busy Mac does it at any other point.
final class Canceller: Sendable {
    private let action = Mutex<(@Sendable () -> Void)?>(nil)
    private let isReady = DispatchSemaphore(value: 0)

    func watch(_ work: Task<some Sendable, any Error>) {
        action.withLock { $0 = { work.cancel() } }
        isReady.signal()
    }

    /// The work can get here before `Task` returns.
    func cancel() {
        isReady.wait()
        isReady.signal()
        action.withLock { $0 }?()
    }
}

func message(_ body: () async throws -> Void) async -> String {
    do { try await body() } catch { return error.localizedDescription }
    return "nothing failed"
}

extension String {
    static let shop = """
        CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE, notes);
        INSERT INTO customers VALUES (1, 'Ada', 'ada@example.com', NULL), (2, 'Bob', 'bob@example.com', 'x'), (3, 'Eve', 'eve@example.com', 4);
        CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, customer INTEGER REFERENCES customers ON DELETE CASCADE, total REAL DEFAULT 0);
        INSERT INTO orders (customer, total) VALUES (1, 9.5), (1, 20), (2, 0.1);
        CREATE INDEX orders_by_customer ON orders (customer);
        CREATE VIEW spent AS SELECT name, sum(total) AS total FROM customers JOIN orders ON customer = customers.id GROUP BY name;
        """
}

/// A file of a dump: empty, and open for reading and writing.
func makeOutput(_ folder: Folder, _ name: String) throws -> FileDescriptor {
    try FileDescriptor.open(folder.path(name), .readWrite, options: [.create, .truncate], permissions: .ownerReadWrite)
}
