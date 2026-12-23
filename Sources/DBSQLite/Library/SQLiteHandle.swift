import CSQLiteShim
import DBCore
import Foundation
import SQLite3

/// One connection to a file. Only one thread uses it at a time.
final class SQLiteHandle {
    /// What a connection is for. The layers that keep a session from writing also stop SQLite from making a copy, so a copy has a connection of
    /// its own, which never runs a statement of anybody else.
    enum Role {
        case session(isReadOnly: Bool, isAgent: Bool)
        /// Only reads the file, to make a copy of all of it.
        case copy
        /// A file of the app itself, in a private folder.
        case ownFile
    }

    let pointer: OpaquePointer
    let interruption: Interruption
    let guardian = StatementGuard()
    let temporaryFiles: TemporaryFiles
    /// SQLite confirmed that no statement can write where only SQLite does (LITE-2).
    let isDefensive: Bool
    /// SQLite confirmed that the file is open only to read.
    let isFileReadOnly: Bool
    private let identity: DatabaseFile.Identity?

    /// It does not look at the file yet: see `checkFile`.
    /// - Parameter path: Absolute, and of a file that exists. For a database of somebody else it is the one of `DatabaseFile`, where nothing is a link.
    ///   Another file can take its place at any moment, so see `isOpen`.
    init(path: String, role: Role, isImmutable: Bool = false, interruption: Interruption = Interruption()) throws {
        let (isReadOnly, followsLinks) = switch role {
        // A person can also open other files, with ATTACH.
        case .session(let isReadOnly, let isAgent): (isReadOnly, !isAgent)
        case .copy: (true, false)
        case .ownFile: (false, true)
        }
        var flags = (isReadOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_PRIVATECACHE | Self.extendedCodes
        if isImmutable { flags |= SQLITE_OPEN_URI }
        if !followsLinks { flags |= SQLITE_OPEN_NOFOLLOW }
        let files = try TemporaryFiles()
        temporaryFiles = files
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(isImmutable ? Self.immutableURI(path) : path, &handle, flags, files.name)
        guard status == SQLITE_OK, let handle else {
            defer {
                sqlite3_close_v2(handle)
                files.drop()
            }
            throw SQLiteFailure(code: status, message: String(cString: sqlite3_errstr(status)), system: handle.map { sqlite3_system_errno($0) } ?? 0).error
        }
        pointer = handle
        self.interruption = interruption
        isDefensive = Self.set(SQLITE_DBCONFIG_DEFENSIVE, true, handle)
        isFileReadOnly = sqlite3_db_readonly(handle, "main") == 1
        var place = stat()
        identity = stat(path, &place) == 0 ? DatabaseFile.Identity(place) : nil
        // From here on, an error closes it in `deinit`.
        if let identity { OpenDatabases.add(identity) }
        guard interruption.attach(to: handle) else { throw DBError.unsupported("This version of SQLite does not let the app stop its statements.") }
        try prepareSettings(role)
    }

    deinit {
        interruption.detach(from: pointer)
        let isUnused = sqlite3_next_stmt(pointer, nil) == nil
        sqlite3_close_v2(pointer)
        if isUnused { temporaryFiles.drop() }
        if let identity { OpenDatabases.remove(identity) }
    }

    private static let extendedCodes = SQLITE_OPEN_EXRESCODE

    /// Only for this one, because a URI has more ways to say things. The rest of its characters are the ones of a path.
    private static func immutableURI(_ path: String) -> String {
        "file:" + path.utf8.map { byte in
            let isPlain = byte == UInt8(ascii: "/") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
                || (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
            return isPlain ? String(UnicodeScalar(byte)) : "%" + (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined() + "?immutable=1"
    }

    // MARK: Settings

    /// - Returns: Whether SQLite confirms it.
    @discardableResult
    static func set(_ option: Int32, _ isOn: Bool, _ handle: OpaquePointer) -> Bool {
        var state: Int32 = -1
        return csqlite_db_config(handle, option, isOn ? 1 : 0, &state) == SQLITE_OK && state == (isOn ? 1 : 0)
    }

    /// https://www.sqlite.org/security.html
    private func prepareSettings(_ role: Role) throws {
        // The functions of a schema can only be the harmless ones.
        guard Self.set(SQLITE_DBCONFIG_TRUSTED_SCHEMA, false, pointer) else { throw DBError.unsupported("This version of SQLite cannot open files that are not trusted.") }
        try run("PRAGMA cell_size_check = ON")
        try run("PRAGMA mmap_size = 0")
        if !SQLiteLibrary.canEmptyLogs {
            Self.set(SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true, pointer)
            try run("PRAGMA wal_autocheckpoint = 0")
        }
        // The app cannot stop a LIKE nor a GLOB, whose time is the length of the text times the one of this. It cannot have others in their place either, because
        // then SQLite would not use an index for them. With the longest text it is half a minute for an agent.
        sqlite3_limit(pointer, SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 500)
        // `Interruption` and `TemporaryFiles` belong to one thread, and no others help to sort.
        sqlite3_limit(pointer, SQLITE_LIMIT_WORKER_THREADS, 0)
        guard case .session(let isReadOnly, let isAgent) = role else { return }

        // A value of a query stays in memory, and one of these is about what the rest of the app can show. All the ones of a row are there at the same time, and
        // `SQLiteLibrary.limitMemory` is what limits that.
        sqlite3_limit(pointer, SQLITE_LIMIT_LENGTH, isAgent ? 16 << 20 : 512 << 20)
        sqlite3_limit(pointer, SQLITE_LIMIT_SQL_LENGTH, isAgent ? 8 << 20 : 256 << 20)
        sqlite3_limit(pointer, SQLITE_LIMIT_VDBE_OP, 5_000_000)
        if isAgent { sqlite3_limit(pointer, SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 250) }
        guard guardian.install(in: pointer) else { throw DBError.unsupported("This version of SQLite does not let the app check the statements.") }
        guardian.hidesPaths = isAgent
        if isReadOnly {
            Self.set(SQLITE_DBCONFIG_ENABLE_TRIGGER, false, pointer)
            sqlite3_limit(pointer, SQLITE_LIMIT_ATTACHED, 0)
            try run("PRAGMA query_only = ON")
        } else {
            // SQLite does not check them unless each connection asks for it. The app of the file most likely does.
            Self.set(SQLITE_DBCONFIG_ENABLE_FKEY, true, pointer)
        }
    }

    // MARK: Statements

    /// A statement ready to run. It ends when nobody has it any more, because one that is left open keeps its locks and makes every later statement
    /// stop after an interruption.
    struct Statement: ~Copyable {
        let pointer: OpaquePointer
        deinit { sqlite3_finalize(pointer) }

        var columnCount: Int { Int(sqlite3_column_count(pointer)) }
        /// It does not write in the database file by itself. It does not mean that it has no effects: see `StatementGuard`.
        var isReadOnly: Bool { sqlite3_stmt_readonly(pointer) != 0 }
        var isExplain: Bool { sqlite3_stmt_isexplain(pointer) != 0 }

        func columnName(_ index: Int) -> String { sqlite3_column_name(pointer, Int32(index)).map { String(cString: $0) } ?? "" }
        /// As in the `CREATE TABLE`. `nil` for an expression.
        func declaredType(_ index: Int) -> String? { sqlite3_column_decltype(pointer, Int32(index)).map { String(cString: $0) } }
    }

    /// Prepares the first statement of a text. `end` is where the rest of it starts.
    /// - Returns: `nil` if there are only blanks, comments and semicolons.
    func prepare(_ text: SQLText, from start: Int, end: inout Int) throws -> Statement? {
        var start = start
        while start < text.count {
            guardian.begin()
            var statement: OpaquePointer?
            let (status, next) = text.withBytes(from: start) { bytes, count in
                var tail: UnsafePointer<CChar>?
                let status = sqlite3_prepare_v3(pointer, bytes, Int32(count), 0, &statement, &tail)
                return (status, start + (tail.map { bytes.distance(to: $0) } ?? 0))
            }
            guard status == SQLITE_OK else { throw failure(status, in: text, from: start) }
            if let statement {
                end = next
                return Statement(pointer: statement)
            }
            // A comment, or a semicolon with nothing before it.
            guard next > start else { break }
            start = next
        }
        end = text.count
        return nil
    }

    /// - Returns: Whether there is a row.
    func step(_ statement: borrowing Statement) throws -> Bool {
        if interruption.reason != nil { throw failure(SQLITE_INTERRUPT) }
        let status = sqlite3_step(statement.pointer)
        switch status {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw failure(status)
        }
    }

    /// Runs one statement of the app, and gives each of its rows to `body`.
    func run(_ sql: String, _ body: (Row) throws -> Void = { _ in }) throws {
        var end = 0
        guard let statement = try prepare(try SQLText(sql), from: 0, end: &end) else { return }
        while try step(statement) { try body(Row(statement: statement.pointer)) }
    }

    func text(_ sql: String) throws -> String? {
        var text: String?
        try run(sql) { text = text ?? $0.value(0).displayText }
        return text
    }

    var isInTransaction: Bool { sqlite3_get_autocommit(pointer) == 0 }

    /// Never fails: SQLite may have ended the transaction by itself, and then there is nothing to do.
    func rollBack() { if isInTransaction { sqlite3_exec(pointer, "ROLLBACK", nil, nil, nil) } }

    // MARK: Failures

    /// - Parameter start: Of the statement in `text`, if the error can have a place in it.
    func failure(_ status: Int32, in text: SQLText? = nil, from start: Int = 0) -> DBError {
        let code = sqlite3_extended_errcode(pointer), message = String(cString: sqlite3_errmsg(pointer)).printable
        switch interruption.reason {
        case .cancelled where status & 0xFF == SQLITE_INTERRUPT || status & 0xFF == SQLITE_BUSY: return .cancelled
        case .timeout where status & 0xFF == SQLITE_INTERRUPT || status & 0xFF == SQLITE_BUSY: return .timeout("The statement took too long and was stopped.")
        case .cancelled, .timeout, nil: break
        }
        if let refusal = guardian.findings.refusal, status & 0xFF != SQLITE_BUSY { return .unsupported(refusal) }
        if status & 0xFF == SQLITE_FULL, let refusal = temporaryFiles.takeRefusal() { return refusal }
        if status & 0xFF == SQLITE_NOMEM, csqlite_memory_refusal() != 0 {
            return .unsupported("The statement was stopped, because it needs more memory than this app gives to one. Ask for fewer columns, or for shorter values.")
        }
        var failure = SQLiteFailure(code: status & 0xFF == code & 0xFF ? code : status, message: message, system: sqlite3_system_errno(pointer))
        if [SQLITE_NOTADB, SQLITE_CANTOPEN].contains(failure.primary) { failure.header = header() }
        guard case .server(var error) = failure.error else { return failure.error }
        let offset = sqlite3_error_offset(pointer)
        if let text, offset >= 0 { error.position = text.utf16Offset(ofByte: start + Int(offset)) }
        return .server(error)
    }

    /// The first bytes of the file, through the descriptor of SQLite: opening the file again and closing it would take away the locks.
    func header() -> SQLiteFailure.Header? {
        var file: UnsafeMutablePointer<sqlite3_file>?
        guard sqlite3_file_control(pointer, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK, let file, let methods = file.pointee.pMethods,
              let read = methods.pointee.xRead else { return nil }
        var bytes = [UInt8](repeating: 0, count: 100)
        guard read(file, &bytes, Int32(bytes.count), 0) == SQLITE_OK else { return nil }
        return SQLiteFailure.Header(isDatabase: bytes.starts(with: SQLiteDatabaseFile.signature), usesLog: bytes[18] == 2 || bytes[19] == 2)
    }

    /// Prepares a query for each table and view, which is when SQLite asks the virtual ones for their columns.
    func connectVirtualTables() throws { try withLowLimits { try run("PRAGMA main.table_list") } }

    /// For what reads the schema and nothing else.
    ///
    /// The PRAGMAs that prepare every view again take the square of their number when one uses another one that uses another one…, and no honest file goes
    /// this deep. And a view can be in the place of a table that a virtual one reads to connect, so what looks like a list runs whatever the file says.
    func withLowLimits<Value>(_ body: () throws -> Value) rethrows -> Value {
        let depth = sqlite3_limit(pointer, SQLITE_LIMIT_EXPR_DEPTH, 100), length = sqlite3_limit(pointer, SQLITE_LIMIT_LENGTH, 8 << 20)
        defer {
            sqlite3_limit(pointer, SQLITE_LIMIT_EXPR_DEPTH, depth)
            sqlite3_limit(pointer, SQLITE_LIMIT_LENGTH, length)
        }
        return try body()
    }

    /// Whether the file that is open is this one. SQLite does not give its descriptor: it only says whether its file still has its path. Somebody who changes the
    /// files back and forth would have to be right each time.
    func isOpen(_ file: DatabaseFile) -> Bool {
        (0..<16).allSatisfy { _ in
            var hasMoved: Int32 = 1
            guard sqlite3_file_control(pointer, "main", SQLITE_FCNTL_HAS_MOVED, &hasMoved) == SQLITE_OK, hasMoved == 0 else { return false }
            return DatabaseFile.Identity(directlyAt: file.path) == file.identity
        }
    }

    /// The header of a file says how many of its pages stay in memory, and it can be all of them. The SQLite of macOS does not count them in its memory, so
    /// `SQLiteLibrary.limitMemory` does not see them. It reads the file.
    func limitCache() throws { try run("PRAGMA main.cache_size = -32768") }

    /// Whether the file can be read at all.
    func checkFile() throws { try run("SELECT count(*) FROM main.sqlite_schema") }
}

/// SQL as SQLite takes it: UTF-8 with a zero at its end.
struct SQLText {
    private let bytes: ContiguousArray<CChar>
    /// Without the zero.
    var count: Int { bytes.count - 1 }

    /// - Throws: When there is a zero in the middle: SQLite would run only what is before it, and nobody would see that there is more.
    init(_ text: String) throws(DBError) {
        guard !text.utf8.contains(0) else { throw .unsupported("The statement contains a zero byte.") }
        guard text.utf8.count < Int(Int32.max) - 1 else { throw .unsupported("The statement is too long.") }
        bytes = text.utf8CString
    }

    func withBytes<Result>(from start: Int, _ body: (UnsafePointer<CChar>, _ count: Int) -> Result) -> Result {
        bytes.withUnsafeBufferPointer { body($0.baseAddress! + start, $0.count - start) }
    }

    func utf16Offset(ofByte offset: Int) -> Int {
        let prefix = bytes.prefix(min(max(0, offset), count)).map { UInt8(bitPattern: $0) }
        return String(decoding: prefix, as: UTF8.self).utf16.count
    }
}

/// The current row of a statement. Only valid until the next step.
struct Row {
    let statement: OpaquePointer

    enum Storage { case null, integer, real, text, blob }

    func storage(_ index: Int) -> Storage {
        switch sqlite3_column_type(statement, Int32(index)) {
        case SQLITE_INTEGER: .integer
        case SQLITE_FLOAT: .real
        case SQLITE_TEXT: .text
        case SQLITE_BLOB: .blob
        default: .null
        }
    }

    /// Without the conversions of SQLite: what comes out is what is stored.
    func value(_ index: Int) -> DBValue {
        switch storage(index) {
        case .null: .null
        case .integer: .int(integer(index))
        case .real: .double(real(index))
        case .text: withText(index) { bytes in String(validating: bytes, as: UTF8.self).map(DBValue.text) ?? .bytes(Data(bytes)) }
        case .blob: .bytes(blob(index))
        }
    }

    func integer(_ index: Int) -> Int64 { sqlite3_column_int64(statement, Int32(index)) }
    func real(_ index: Int) -> Double { sqlite3_column_double(statement, Int32(index)) }

    /// In UTF-8, also when the file has it in UTF-16. Nothing checks that it is valid.
    func withText<Result>(_ index: Int, _ body: (UnsafeBufferPointer<UInt8>) -> Result) -> Result {
        // In this order: the length is of the last form that was asked for.
        let start = sqlite3_column_text(statement, Int32(index))
        return body(UnsafeBufferPointer(start: start, count: start == nil ? 0 : Int(sqlite3_column_bytes(statement, Int32(index)))))
    }

    func blob(_ index: Int) -> Data {
        guard let start = sqlite3_column_blob(statement, Int32(index)) else { return Data() }
        return Data(bytes: start, count: Int(sqlite3_column_bytes(statement, Int32(index))))
    }

    /// In memory, about.
    func size(_ index: Int) -> Int {
        switch storage(index) {
        case .null, .integer, .real: 0
        case .text, .blob: Int(sqlite3_column_bytes(statement, Int32(index)))
        }
    }
}
