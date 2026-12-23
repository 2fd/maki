import DBCore
import DBPostgres
import Darwin
import Foundation
import System

/// Dumps and restores with the connections of the app (DMP-*).
///
/// Each one has a session of its own, which closes when it ends, however it ends. What the user chose and confirmed is a matter of
/// whoever calls.
public struct DumpService: DumpProviding {
    private let sessions: any SessionProviding
    private let tools: PostgresTools
    private let space: DiskSpace
    /// For the private copies of database files.
    private let folder: URL

    /// - Parameter sessions: The provider of the rest of the app, so that dumps share its SSH tunnels. Its sessions have to conform to
    ///   `DumpingSession` when the ones of the driver do.
    public init(sessions: any SessionProviding) { self.init(sessions: sessions, tools: PostgresTools(), space: DiskSpace()) }

    init(sessions: any SessionProviding, tools: PostgresTools, space: DiskSpace, folder: URL = FileManager.default.temporaryDirectory) {
        self.sessions = sessions
        self.tools = tools
        self.space = space
        self.folder = folder
    }

    // MARK: Before anything is asked

    /// For PostgreSQL it looks for `pg_dump`, which both formats need. That it is too old for the server is known only after connecting:
    /// `dump` says it.
    @concurrent
    public func availability(of format: DumpFormat, for config: ConnectionConfig) async -> DumpAvailability {
        do { try Self.check(format, for: config) } catch { return .unavailable(error.localizedDescription) }
        return config.engine == .postgres ? await tools.availability() : .available
    }

    /// Only an archive of PostgreSQL needs a tool, `pg_restore`. The app restores the other files by itself.
    @concurrent
    public func availability(restoring file: FileDescriptor, for config: ConnectionConfig) async -> DumpAvailability {
        if let reason = config.engine.missingDumpsReason { return .unavailable(reason) }
        guard config.engine == .postgres, let input = try? DumpReader(file), (try? PostgresArchive.isArchive(input)) == true else { return .available }
        return await PostgresArchive.availability(of: input, tools: tools)
    }

    /// The position of the file stays as it is.
    /// - Throws: `DBError`, also when the file can be read but never restored.
    @concurrent
    public func inspect(_ file: FileDescriptor) async throws -> DumpInspection {
        try await Self.withKnownErrors {
            let position = lseek(file.rawValue, 0, SEEK_CUR)
            // The tools of PostgreSQL move it.
            defer { if position >= 0 { lseek(file.rawValue, position, SEEK_SET) } }
            return try await DumpFile(file).inspect(tools: tools, folder: folder)
        }
    }

    // MARK: Work

    @concurrent
    public func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: FileDescriptor, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await Self.withKnownErrors {
            try Self.check(request.format, for: config)
            try Self.checkDatabase(of: config)
            guard file.isRegularFile else { throw DBError.file("A dump can only be written to a regular file.") }
            progress(DumpProgress(current: "Connecting"))
            return try await withSession(for: config, isReadOnly: true) { session in
                try await space.check(request, of: session, on: file)
                let output = DumpWriter(file)
                let report = try await session.dump(request, to: output, progress: progress)
                try output.flush()
                return report
            }
        }
    }

    @concurrent
    public func restore(_ file: FileDescriptor, into config: ConnectionConfig, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await Self.withKnownErrors {
            if let reason = config.engine.missingDumpsReason { throw DBError.unsupported(reason) }
            try Self.checkDatabase(of: config)
            let source = try DumpFile(file)
            progress(DumpProgress(current: "Checking the file", totalBytes: source.input.size))
            // Not the inspection that somebody showed before: what the file is, is decided by the bytes that go to the server.
            let inspection = try await source.inspect(for: config, tools: tools, folder: folder)
            progress(DumpProgress(current: "Connecting", totalBytes: source.input.size))
            return try await withSession(for: config, isReadOnly: false) { session in
                try await session.restore(inspection, from: source.input, options: options, progress: progress)
            }
        }
    }

    /// The session is of the kind that never connects again by itself. In the middle of this, a second connection would be wrong, and
    /// through a tunnel that dropped it would go to a port of nobody.
    private func withSession(for config: ConnectionConfig, isReadOnly: Bool, _ body: (any DumpingSession) async throws -> DumpReport) async throws -> DumpReport {
        let session = try await sessions.openSession(for: config, purpose: .agent(readOnly: isReadOnly))
        do {
            guard let session = session as? any DumpingSession else { throw DBError.unsupported("This connection does not offer dumps.") }
            let report = try await body(session)
            await session.close()
            return report
        } catch {
            await session.close()
            throw error
        }
    }

    // MARK: Checks

    private static func check(_ format: DumpFormat, for config: ConnectionConfig) throws(DBError) {
        if let reason = config.engine.missingDumpsReason { throw .unsupported(reason) }
        guard config.dumpFormats.contains(format) else {
            throw .unsupported("\(config.serviceKind.displayName) has no dumps in this format, but in \(config.dumpFormats.map(\.nameForPeople).joined(separator: " or ")).")
        }
    }

    /// Without one, each server chooses a different thing, and nobody would know where a restore wrote.
    private static func checkDatabase(of config: ConnectionConfig) throws(DBError) {
        guard !config.hasDatabases || config.engine == .redis || config.database?.isEmpty == false else { throw .unsupported("Choose a database first.") }
    }

    /// Whatever fails is a `DBError`. The text of another error was not written for people, and nobody knows what it can have (CON-9).
    private static func withKnownErrors<Value>(_ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch {
            throw switch error {
            case let error as DBError: error
            case let error as ServerError: DBError.server(error)
            case is CancellationError: DBError.cancelled
            default: DBError.connection("The work stopped because of a problem that \(AppIdentity.appName) does not know. Try again.")
            }
        }
    }
}

extension DumpFormat {
    var nameForPeople: String {
        switch self {
        case .postgresCustom: "the custom format of pg_dump"
        case .sql: "SQL"
        case .mongoArchive: "an archive of mongodump"
        case .redisKeys: "a .redisdump file"
        case .sqliteDatabase: "a database file"
        }
    }
}

extension FileDescriptor {
    /// `nil` if the descriptor is not open.
    var status: stat? {
        var status = Darwin.stat()
        return fstat(rawValue, &status) == 0 ? status : nil
    }

    var isRegularFile: Bool { status.map { $0.st_mode & S_IFMT == S_IFREG } ?? false }
}
