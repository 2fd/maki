import DBCore
import Foundation

/// A database file that somebody wants to restore (DMP-15).
public enum SQLiteDatabaseFile {
    /// https://www.sqlite.org/fileformat2.html#the_database_header
    public static let signature = Data("SQLite format 3\0".utf8)

    /// - Parameter head: The start of a file.
    public static func recognizes(_ head: Data) -> Bool { head.starts(with: signature) }

    /// What the file has. SQLite needs a path, so it works on a private copy, and the position of `input` stays as it is. Whether every page is right is
    /// checked before the restore, and not here.
    /// - Parameter folder: Where the copy goes. It is deleted at the end.
    public static func inspect(_ input: DumpReader, folder: URL = FileManager.default.temporaryDirectory) async throws -> DumpInspection {
        let interruption = Interruption(), call = interruption.makeCall()
        return try await withTaskCancellationHandler {
            try await SQLiteWorker().run {
                interruption.begin(call)
                defer { interruption.end() }
                guard !Task.isCancelled else { throw DBError.cancelled }
                let source = try RestoredFile(input, in: try PrivateFolder(in: folder), interruption: interruption)
                let names = try source.objects()
                return DumpInspection(format: .sqliteDatabase, engine: .sqlite, source: source.writer, objects: names, isDestructive: true,
                                      warnings: ["Everything in the database is replaced, also what the file does not have."] + source.warnings)
            }
        } onCancel: {
            interruption.cancel(call)
        }
    }
}

/// A thread for SQLite when there is no session.
private actor SQLiteWorker {
    private nonisolated let thread = SQLiteThread()
    nonisolated var unownedExecutor: UnownedSerialExecutor { thread.asUnownedSerialExecutor() }

    func run<Value: Sendable>(_ body: @Sendable () throws -> Value) throws -> Value {
        SQLiteLibrary.limitMemory(to: SQLiteLibrary.memoryOfCopies)
        return try body()
    }
}

/// The private copy of a file that somebody gave, open.
struct RestoredFile {
    let handle: SQLiteHandle
    /// The file goes away with it.
    private let folder: PrivateFolder
    private let header: Data

    init(_ input: DumpReader, in folder: PrivateFolder, interruption: Interruption, onPiece: (Int64) -> Void = { _ in }) throws {
        self.folder = folder
        header = try DumpReader(input.file).read(upTo: 100)
        guard header.count == 100, SQLiteDatabaseFile.recognizes(header) else { throw DBError.file("The file is not a SQLite database, or it is encrypted.") }
        try folder.check(space: input.size)
        let path = try folder.makeFile("restore.db")
        try FileCopy.read(input, into: path) { bytes in
            guard interruption.reason == nil else { throw DBError.cancelled }
            onPiece(bytes)
        }
        handle = try SQLiteHandle(path: path, role: .ownFile, interruption: interruption)
        try handle.checkFile()
        try handle.limitCache()
    }

    private var usesLog: Bool { header[18] == 2 || header[19] == 2 }

    /// The version of SQLite that wrote it last.
    var writer: String {
        let number = header[96..<100].reduce(0) { $0 << 8 | Int($1) }
        return number >= 3_000_000 && number < 4_000_000 ? "SQLite \(number / 1_000_000).\(number / 1000 % 1000).\(number % 1000)" : "SQLite"
    }

    var warnings: [String] {
        usesLog ? ["The database of the file uses a log (WAL). If the file was copied without its “-wal”, its last changes are not here."] : []
    }

    /// Tables and views of the user, in the order of the file.
    func objects() throws -> [String] {
        var hidden: Set<String> = []
        try handle.withLowLimits {
            try handle.run("SELECT name FROM pragma_table_list WHERE type = 'shadow'") { if case .text(let name) = $0.value(0) { hidden.insert(name) } }
        }
        var names: [String] = []
        try handle.run("SELECT name FROM sqlite_schema WHERE type IN ('table', 'view') ORDER BY rowid") { row in
            guard case .text(let name) = row.value(0), !hidden.contains(name), !name.folded.hasPrefix("sqlite_") else { return }
            names.append(name)
        }
        return names
    }

    func checkIntegrity() throws {
        var problems: [String] = []
        try handle.run("PRAGMA quick_check(5)") { problems.append($0.value(0).displayText ?? "") }
        guard problems != ["ok"] else { return }
        throw DBError.file("The file is damaged, so nothing was restored: \(problems.map(\.printable).joined(separator: "; ")).")
    }
}
