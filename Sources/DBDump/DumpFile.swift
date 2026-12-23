import DBCore
import DBLanguage
import DBMongo
import DBPostgres
import DBRedis
import DBSQLite
import Darwin
import Foundation
import System

/// A file that somebody wants to restore. What it is depends on what it has inside, because anybody can change its name.
struct DumpFile {
    let input: DumpReader

    init(_ file: FileDescriptor) throws {
        if let status = file.status, status.st_mode & S_IFMT == S_IFDIR {
            throw DBError.unsupported("It is a folder. Dumps in many files, such as the ones of “pg_dump --format=directory” or “mongodump --out”, cannot be restored "
                + "here. Make the dump in one file: with “pg_dump --format=custom” or “mongodump --archive=file”.")
        }
        input = try DumpReader(file)
    }

    // MARK: Contents

    /// - Parameters:
    ///   - target: Where it will be restored. `nil` when nobody chose it yet.
    ///   - folder: For the private copy that SQLite needs to look into a database file. It goes away at the end.
    /// - Throws: When it could never be restored, or not there.
    func inspect(for target: ConnectionConfig? = nil, tools: PostgresTools, folder: URL) async throws -> DumpInspection {
        let format = try format()
        // First, because it may be a file that not even its own tools could read here.
        if let target, !target.dumpFormats.contains(format) { throw Self.mismatch(format, target) }
        return switch format {
        case .postgresCustom: try await PostgresArchive.inspect(input, tools: tools)
        case .mongoArchive: try MongoArchive.inspect(input)
        case .redisKeys: try await RedisDumpFile.inspect(input)
        case .sql: try await inspectScript(for: target)
        case .sqliteDatabase: try await SQLiteDatabaseFile.inspect(input, folder: folder)
        }
    }

    private func inspectScript(for target: ConnectionConfig?) async throws -> DumpInspection {
        let engine = target?.engine
        var script = try await SQLScriptInspector.inspect(input)
        if script.dump.engine == nil, let engine, let dialect = SQLDialect(engine: engine) {
            script = try await SQLScriptInspector.inspect(input, dialect: dialect)
        }
        if let target, let origin = script.dump.engine, origin != engine { throw Self.mismatch("a dump of \(origin.displayName)", target) }
        // If nobody knows the engine, some of them can be of the one that the file is not for.
        guard script.dump.engine == nil || script.refusals.isEmpty else { throw Self.refused(for: script.refusals) }
        var inspection = script.dump
        if inspection.objects.isEmpty { inspection.warnings.append("The file does not create or fill any table or view, so it may not be a dump.") }
        return inspection
    }

    private static func mismatch(_ format: DumpFormat, _ target: ConnectionConfig) -> DBError {
        guard format == .sqliteDatabase, target.engine == .sqlite else { return mismatch(format.origin, target) }
        return .unsupported("The file is \(format.origin), and \(target.serviceKind.displayName) only takes SQL. "
            + "Write it as SQL first, for example with “sqlite3 file.db .dump > file.sql” in Terminal. Nothing was restored.")
    }

    private static func mismatch(_ origin: String, _ target: ConnectionConfig) -> DBError {
        .unsupported("The file is \(origin), and this connection is to \(target.serviceKind.displayName). Nothing was restored.")
    }

    private static func refused(for reasons: [String]) -> DBError {
        let shown = reasons.prefix(5), rest = reasons.count - shown.count
        return .unsupported((shown + (rest > 0 ? ["There are \(rest) more problems like these."] : []) + ["The file cannot be restored."]).joined(separator: "\n"))
    }

    // MARK: Format

    private static let headLength = 1 << 16

    private func format() throws -> DumpFormat {
        let head = try DumpReader(input.file).read(upTo: Self.headLength)
        guard !head.isEmpty else { throw DBError.file("The file is empty.") }
        if try PostgresArchive.isArchive(input) { return .postgresCustom }
        if MongoArchive.recognizes(head.prefix(MongoArchive.signatureLength)) { return .mongoArchive }
        if RedisDumpFile.recognizes(head.prefix(RedisDumpFile.signatureLength)) { return .redisKeys }
        if SQLiteDatabaseFile.recognizes(head) { return .sqliteDatabase }
        if let reason = ForeignFile.explanation(for: head) { throw DBError.unsupported(reason) }
        return .sql
    }
}

private extension DumpFormat {
    var origin: String {
        switch self {
        case .postgresCustom: "a dump of PostgreSQL"
        case .sql: "an SQL file"
        case .mongoArchive: "a dump of MongoDB"
        case .redisKeys: "a dump of Redis"
        case .sqliteDatabase: "a database of SQLite"
        }
    }
}
