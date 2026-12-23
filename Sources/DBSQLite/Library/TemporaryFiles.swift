import CSQLiteShim
import DBCore
import SQLite3

/// The temporary files of one connection, where SQLite sorts and groups. SQLite has no limit for them, and a statement that only reads can fill the disk.
///
/// They can never take more than what they leave free in the disk, nor the last gigabyte.
final class TemporaryFiles {
    private let files: OpaquePointer
    private var most: Int64?

    init() throws(DBError) {
        guard let files = csqlite_files_create() else { throw .unsupported("The SQLite of this Mac does not let the app limit its temporary files.") }
        self.files = files
        limit(to: nil)
    }

    /// For `sqlite3_open_v2`.
    var name: UnsafePointer<CChar> { csqlite_files_name(files) }

    func limit(to most: Int64?, leaving reserve: Int64 = 1 << 30) {
        self.most = most
        csqlite_files_limit(files, most ?? -1, reserve)
    }

    /// Why SQLite said that the disk is full, if it was because of a limit.
    func takeRefusal() -> DBError? {
        let reason: String
        switch Int(csqlite_files_refusal(files)) {
        case CSQLITE_FILES_TOO_LARGE: reason = "it needs more than \(byteCount(most ?? 0)) of temporary files, which is the most for an agent"
        case CSQLITE_FILES_DISK_LOW: reason = "its temporary files were about to fill the disk of this Mac"
        default: return nil
        }
        return .server(ServerError(message: "The statement was stopped because \(reason). Sort, group or join fewer rows, or leave out the columns with long values.",
                                   code: SQLiteFailure.name(of: SQLITE_FULL)))
    }

    /// Only after the connection closed. If something of it is still in use, they are never freed.
    func drop() { csqlite_files_drop(files) }
}
