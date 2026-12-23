import DBCore
import Foundation
import SQLite3

/// The SQLite of this Mac in the place of the one of a service. Each fake adds the rules of its own. Not safe for two calls at once.
final class RealSQLite: @unchecked Sendable {
    enum Value { case null, integer(Int64), real(Double), text(Data), blob(Data) }
    struct Failure: Error { let code: Int32; let message: String; let offset: Int }
    struct Column { let name: String; let declared: String? }
    struct Output { var columns: [Column] = []; var rows: [[Value]] = []; var changes = 0; var isReadOnly = true }

    let pointer: OpaquePointer

    init(_ sql: String = "", path: String = ":memory:") throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_URI, nil) == SQLITE_OK, let handle else {
            throw Failure(code: 1, message: "cannot open", offset: -1)
        }
        pointer = handle
        try script(sql)
    }
    /// As `sqlite3` reads it. The library of macOS does not let anybody make the one table that already is there.
    convenience init(dump: String) throws { try self.init(dump.replacing("CREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);\n", with: "")) }
    deinit { sqlite3_close_v2(pointer) }

    var isAutocommit: Bool { sqlite3_get_autocommit(pointer) != 0 }
    var failure: Failure { Failure(code: sqlite3_extended_errcode(pointer), message: String(cString: sqlite3_errmsg(pointer)), offset: Int(sqlite3_error_offset(pointer))) }

    func script(_ sql: String) throws { guard sqlite3_exec(pointer, sql, nil, nil, nil) == SQLITE_OK else { throw failure } }

    /// Runs the first statement and gives what is after it.
    func run(_ sql: some Collection<UInt8>, parameters: [String] = [], stopAt limit: Int = .max, onRow: (([Value]) -> Void)? = nil) throws -> (output: Output?, rest: Data) {
        let bytes = Data(sql)
        var statement: OpaquePointer?, used = 0
        let status = bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int32 in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return SQLITE_OK }
            var tail: UnsafePointer<CChar>?
            let status = sqlite3_prepare_v2(pointer, base, Int32(buffer.count), &statement, &tail)
            used = tail.map { $0 - base } ?? buffer.count
            return status
        }
        guard status == SQLITE_OK else { throw failure }
        let rest = Data(bytes.dropFirst(used))
        guard let statement else { return (nil, rest) }
        defer { sqlite3_finalize(statement) }
        for (index, text) in parameters.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw failure }
        }
        var output = Output(isReadOnly: sqlite3_stmt_readonly(statement) != 0)
        output.columns = (0..<sqlite3_column_count(statement)).map { Column(name: String(cString: sqlite3_column_name(statement, $0)), declared: sqlite3_column_decltype(statement, $0).map { String(cString: $0) }) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let row = (0..<sqlite3_column_count(statement)).map { Self.value(statement, $0) }
                if let onRow { onRow(row) } else { output.rows.append(row) }
            case SQLITE_DONE:
                if !output.isReadOnly { output.changes = Int(sqlite3_changes(pointer)) }
                return (output, rest)
            default: throw failure
            }
        }
    }

    private static func value(_ statement: OpaquePointer, _ index: Int32) -> Value {
        func data(_ start: UnsafeRawPointer?) -> Data { start.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, index))) } ?? Data() }
        return switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT: .text(data(UnsafeRawPointer(sqlite3_column_text(statement, index))))
        case SQLITE_BLOB: .blob(data(sqlite3_column_blob(statement, index)))
        default: .null
        }
    }

    /// The first column of each row, for the checks of a test.
    func texts(_ sql: String) throws -> [String] {
        try run(sql.utf8).output?.rows.map { row in
            switch row[0] {
            case .null: "NULL"
            case .integer(let number): String(number)
            case .real(let number): String(number)
            case .text(let data): String(decoding: data, as: UTF8.self)
            case .blob(let data): "x" + data.map { String(format: "%02x", $0) }.joined()
            }
        } ?? []
    }

    /// Everything that it has, with the class of each value.
    func contents() throws -> [String] {
        let tables = try texts("SELECT name FROM pragma_table_list WHERE schema = 'main' AND type IN ('table', 'virtual') AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '\\_cf\\_%' ESCAPE '\\' ORDER BY name")
        var lines = try texts("SELECT type || ' ' || sql FROM sqlite_schema WHERE sql NOT NULL AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '\\_cf\\_%' ESCAPE '\\' AND tbl_name IN (SELECT name FROM pragma_table_list WHERE type <> 'shadow') ORDER BY type, name")
        for table in tables {
            let columns = try texts("SELECT name FROM pragma_table_xinfo('\(table.replacing("'", with: "''"))') WHERE hidden <> 1").map { "quote(\($0.asQuoted)) || typeof(\($0.asQuoted)) || hex(\($0.asQuoted))" }
            lines += try texts("SELECT \(columns.joined(separator: " || '|' || ")) FROM \(table.asQuoted)").sorted().map { "\(table): \($0)" }
        }
        return lines
    }
}

extension String {
    var asQuoted: String { "\"\(replacing("\"", with: "\"\""))\"" }
    /// As a JSON string.
    var asJSON: String { String(decoding: try! JSONEncoder().encode(self), as: UTF8.self) }

    static let shop = """
        CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE, notes);
        INSERT INTO customers VALUES (1, 'Ada', 'ada@example.com', NULL), (2, 'Bob', 'bob@example.com', 'x'), (3, 'Eve', 'eve@example.com', 4);
        CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, customer INTEGER REFERENCES customers ON DELETE CASCADE, total REAL DEFAULT 0);
        INSERT INTO orders (customer, total) VALUES (1, 9.5), (1, 20), (2, 0.1);
        CREATE INDEX orders_by_customer ON orders (customer);
        CREATE VIEW spent AS SELECT name, sum(total) AS total FROM customers JOIN orders ON customer = customers.id GROUP BY name;
        """

    /// Every kind of value, and what a copy can get wrong.
    static let everything = """
        CREATE TABLE "odd ""name" (a, "b c" TEXT, made AS (a * 2), kept INTEGER AS (a + 1) STORED, last);
        INSERT INTO "odd ""name" (a, "b c", last) VALUES (1, 'it''s', NULL), (2.5, 'two\nlines -- and '';''', X'00FF'), (9223372036854775807, CAST(X'610062' AS TEXT), 9e999), (-9007199254740993, 'x', 1e-300), (3.0, '', X'');
        CREATE TABLE compact (a TEXT, b INTEGER, c, PRIMARY KEY (b DESC, a)) WITHOUT ROWID;
        INSERT INTO compact VALUES ('x', 1, 'one'), ('y;', 1, 'two'), ('x', 2, NULL);
        CREATE TABLE counted (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT) STRICT;
        INSERT INTO counted (v) VALUES ('a'), ('b'), ('c'); DELETE FROM counted WHERE id = 3;
        CREATE INDEX by_v ON counted (v DESC) WHERE v <> '';
        CREATE TABLE log (what, at DEFAULT 'now');
        CREATE TRIGGER logs AFTER INSERT ON counted WHEN new.v <> ';' BEGIN INSERT INTO log (what) VALUES ('new; ' || new.v); SELECT CASE WHEN 1 THEN 2 END; END;
        CREATE VIEW names AS SELECT v FROM counted;
        CREATE VIRTUAL TABLE notes USING fts5(body, tag UNINDEXED);
        INSERT INTO notes (rowid, body, tag) VALUES (5, 'running far', 'x'), (9, 'gone', 'y'); DELETE FROM notes WHERE rowid = 9;
        """
}

extension DatabaseSession {
    func one(_ sql: String, rowLimit: Int? = nil, timeout: Duration? = nil) async throws -> ResultSet {
        guard let result = try await execute(sql, options: ExecuteOptions(rowLimit: rowLimit, timeout: timeout)).last else { throw DBError.protocolViolation("no result") }
        return result
    }
}

func failure(_ body: () async throws -> Void) async -> DBError? {
    do { try await body() } catch { return error as? DBError ?? .protocolViolation("not a DBError: \(error)") }
    return nil
}

/// Names of SQLite for the errors, as the services write them.
func codeName(_ code: Int32) -> String {
    switch code & 0xFF {
    case SQLITE_CONSTRAINT: "SQLITE_CONSTRAINT"
    case SQLITE_AUTH: "SQLITE_AUTH"
    case SQLITE_TOOBIG: "SQLITE_TOOBIG"
    case SQLITE_BUSY: "SQLITE_BUSY"
    case SQLITE_READONLY: "SQLITE_READONLY"
    default: "SQLITE_ERROR"
    }
}
