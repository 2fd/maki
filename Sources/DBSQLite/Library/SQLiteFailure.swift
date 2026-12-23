import DBCore
import Darwin
import Foundation
import SQLite3

/// Turns what SQLite says about a failure into what people can use.
struct SQLiteFailure {
    /// Extended, as in `SQLITE_CONSTRAINT_UNIQUE`.
    let code: Int32
    let message: String
    /// Of a UTF-8 byte in the statement.
    var offset: Int?
    /// `errno` of the last call to the disk.
    var system: Int32 = 0
    /// What the first bytes of the file say, if anybody asked.
    var header: Header?

    struct Header {
        /// It starts as every database of SQLite.
        let isDatabase: Bool
        /// It keeps its changes in a log (WAL).
        let usesLog: Bool
    }

    var primary: Int32 { code & 0xFF }

    var error: DBError {
        switch primary {
        case SQLITE_NOTADB: return .file(header?.isDatabase == true
            ? "The file starts as a SQLite database, but the rest is encrypted or damaged. This app does not open encrypted files."
            : "The file is encrypted, or it is not a SQLite database. This app does not open encrypted files.")
        case SQLITE_CORRUPT:
            if code == Self.damagedVirtualTable { return .file("A virtual table of the file is damaged, such as a full-text index: \(message).") }
            return .file("The database file is damaged: \(message). Work on a copy, and try “sqlite3 file .recover” to save its rows.")
        case SQLITE_BUSY, SQLITE_LOCKED:
            return server("The file is in use by another app, which did not let go of it in time. Try again.")
        case SQLITE_CANTOPEN: return .file(cannotOpen)
        case SQLITE_READONLY: return .file(readOnly)
        case SQLITE_FULL: return .file("There is not enough space on the disk.")
        // It has the lock through a descriptor that only reads, and the others of this process share it.
        case SQLITE_IOERR where code == Self.cannotLock && system == EBADF: return server("The file is in use by another session of \(AppIdentity.appName). Try again.")
        case SQLITE_IOERR: return .file(isForbidden ? DatabaseFile.notAllowed : "The disk failed to read or write the file: \(systemMessage ?? message).")
        case SQLITE_PERM: return .file(DatabaseFile.notAllowed)
        case SQLITE_NOMEM: return .file("There is not enough memory for this statement.")
        case SQLITE_TOOBIG: return server("The statement, or one of its values, is larger than this app accepts.")
        default:
            // `trusted_schema` is off.
            guard message.hasPrefix("unsafe use of ") else { return server(message) }
            return server("The schema of the file uses \(message.dropFirst("unsafe use of ".count)), which SQLite does not allow in a file that is not trusted. Use it in a query of your own.")
        }
    }

    private func server(_ message: String) -> DBError { .server(ServerError(message: message, code: Self.name(of: code))) }

    private var isForbidden: Bool { system == EACCES || system == EPERM }
    private var systemMessage: String? { system == 0 ? nil : String(cString: strerror(system)) }

    private var cannotOpen: String {
        // The path had none when the app looked at it, a moment before.
        if code == Self.isLink { return DatabaseFile.behindLink }
        if header?.usesLog == true {
            return "The database keeps its changes in a log (WAL), and to read it SQLite needs the files “-wal” and “-shm” next to it. They are not there or cannot be read, "
                + "and it cannot make them in this folder. Copy the database to another folder, or mark it as immutable if no app is using it."
        }
        return isForbidden ? DatabaseFile.notAllowed : "The file cannot be opened: \(systemMessage ?? message)."
    }

    private var readOnly: String {
        switch code {
        case Self.needsRollback, Self.needsRecovery:
            "An app stopped in the middle of a change and left the file half-written. SQLite repairs it when it can write: open it with the app that it belongs to, "
                + "or with a connection here that is not read-only."
        case Self.cannotMakeJournal: "The folder of the file does not let SQLite make the journal that it needs to write. Nothing was changed."
        case Self.wasMoved: "The file was moved, deleted or replaced while it was open. Nothing was changed."
        default: "The file can only be read here. Nothing was changed."
        }
    }

    // Swift does not import the macros with an expression.
    private static let needsRecovery = SQLITE_READONLY | 1 << 8
    private static let needsRollback = SQLITE_READONLY | 3 << 8
    private static let wasMoved = SQLITE_READONLY | 4 << 8
    private static let cannotMakeJournal = SQLITE_READONLY | 6 << 8
    private static let cannotLock = SQLITE_IOERR | 15 << 8
    private static let isLink = SQLITE_CANTOPEN | 6 << 8
    private static let damagedVirtualTable = SQLITE_CORRUPT | 1 << 8

    // MARK: Names

    static func name(of code: Int32) -> String {
        let primary = code & 0xFF, detail = code >> 8
        guard let name = names[primary] else { return "SQLITE_\(code)" }
        guard primary == SQLITE_CONSTRAINT, detail > 0, detail <= constraints.count else { return "SQLITE_\(name)" }
        return "SQLITE_\(name)_\(constraints[Int(detail) - 1])"
    }

    private static let names: [Int32: String] = [
        SQLITE_ERROR: "ERROR", SQLITE_INTERNAL: "INTERNAL", SQLITE_PERM: "PERM", SQLITE_ABORT: "ABORT", SQLITE_BUSY: "BUSY", SQLITE_LOCKED: "LOCKED",
        SQLITE_NOMEM: "NOMEM", SQLITE_READONLY: "READONLY", SQLITE_INTERRUPT: "INTERRUPT", SQLITE_IOERR: "IOERR", SQLITE_CORRUPT: "CORRUPT",
        SQLITE_FULL: "FULL", SQLITE_CANTOPEN: "CANTOPEN", SQLITE_SCHEMA: "SCHEMA", SQLITE_TOOBIG: "TOOBIG", SQLITE_CONSTRAINT: "CONSTRAINT",
        SQLITE_MISMATCH: "MISMATCH", SQLITE_MISUSE: "MISUSE", SQLITE_AUTH: "AUTH", SQLITE_RANGE: "RANGE", SQLITE_NOTADB: "NOTADB",
    ]
    private static let constraints = ["CHECK", "COMMITHOOK", "FOREIGNKEY", "FUNCTION", "NOTNULL", "PRIMARYKEY", "TRIGGER", "UNIQUE", "VTAB", "ROWID", "PINNED", "DATATYPE"]
}
