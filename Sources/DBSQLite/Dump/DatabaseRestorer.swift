import DBCore
import Foundation
import SQLite3

/// Puts a whole database in the place of another one, through SQLite: the other apps that have the file open see either the old one or the new one, and
/// never a file that was replaced under them (DMP-15).
struct DatabaseRestorer {
    private let input: DumpReader
    private let target: SQLiteHandle
    private let options: RestoreOptions
    private let patience: Duration
    private let folder: PrivateFolder
    private let progress: DumpProgressHandler

    /// About a megabyte with the usual pages: how much is copied between two looks at whether to go on.
    private static let step: Int32 = 256

    init(_ input: DumpReader, into target: SQLiteHandle, options: RestoreOptions, patience: Duration, folder: PrivateFolder, progress: @escaping DumpProgressHandler) {
        self.input = input
        self.target = target
        self.options = options
        self.patience = patience
        self.folder = folder
        self.progress = progress
    }

    func run() throws -> DumpReport {
        report("Reading the file")
        let source = try RestoredFile(input, in: folder, interruption: target.interruption)
        report("Checking the file")
        try source.checkIntegrity()
        let objects = try source.objects()
        try checkTarget()
        try matchPages(of: source)
        do { try copy(source.handle, objects: objects.count) } catch let error as DBError { throw error.adding("The database is as it was.") }
        // It cannot be undone any more, so to say that it was cancelled would be false.
        target.interruption.end()
        try target.checkFile()
        progress(DumpProgress(completedObjects: objects.count, totalObjects: objects.count, bytes: input.size, totalBytes: input.size))
        return DumpReport(objects: objects.count, items: nil, bytes: input.size, warnings: source.warnings)
    }

    private func report(_ current: String, _ bytes: Int64 = 0) { progress(DumpProgress(current: current, bytes: bytes, totalBytes: input.size)) }

    /// There is no way to add a database to another one: it takes the place of everything.
    private func checkTarget() throws {
        guard !options.replacesExisting, try target.text("SELECT 1 FROM main.sqlite_schema WHERE name NOT LIKE 'sqlite!_%' ESCAPE '!' LIMIT 1") != nil else { return }
        throw DBError.unsupported("The database is not empty, and a database file takes the place of everything in it. Choose to replace what exists, or restore it in an "
            + "empty database.")
    }

    /// A database with a log cannot change the size of its pages.
    private func matchPages(of source: RestoredFile) throws {
        // The copy does not need a log, and the target keeps its own way.
        try source.handle.run("PRAGMA journal_mode = DELETE")
        guard try target.text("PRAGMA main.journal_mode") == "wal", let size = try target.text("PRAGMA main.page_size"), let number = Int(size),
              try source.handle.text("PRAGMA page_size") != size else { return }
        report("Changing the size of the pages")
        try source.handle.run("PRAGMA page_size = \(number)")
        try source.handle.run("VACUUM")
        guard try source.handle.text("PRAGMA page_size") == size else { throw DBError.unsupported("The pages of the file have another size than the ones of the database.") }
    }

    private func copy(_ source: SQLiteHandle, objects: Int) throws {
        guard let backup = sqlite3_backup_init(target.pointer, "main", source.pointer, "main") else { throw target.failure(sqlite3_errcode(target.pointer)) }
        var status = SQLITE_OK
        while status == SQLITE_OK, target.interruption.reason == nil {
            // SQLite waits by itself for the other apps, as in any other statement.
            status = sqlite3_backup_step(backup, Self.step)
            let total = Int64(sqlite3_backup_pagecount(backup)), rest = Int64(sqlite3_backup_remaining(backup))
            if total > 0 {
                progress(DumpProgress(current: "Replacing the database", totalObjects: objects, bytes: Int64(Double(input.size) * Double(total - rest) / Double(total)),
                                      totalBytes: input.size))
            }
        }
        // Before the end, this undoes everything.
        let end = sqlite3_backup_finish(backup)
        guard status != SQLITE_DONE || end != SQLITE_OK else { return }
        if target.interruption.reason != nil { throw DBError.cancelled }
        throw target.failure(status == SQLITE_DONE ? end : status)
    }
}
