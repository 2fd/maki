import DBCore
import DBPolicy
import Foundation
import Observation
import System

/// What the user sees and chooses before a restore (DMP-6, DMP-7, DMP-8). From its first moment it works with a private copy of the file.
@MainActor @Observable
final class RestoreDraft: Identifiable {
    enum Phase {
        case reading
        case unreadable(Failure)
        /// Only a tool that is not on this Mac can tell what the file has (DMP-5). `toolProblem` says how to get it.
        case needsTool(any RestoreCopy)
        case ready(DumpInspection, any RestoreCopy)
    }

    nonisolated let id = UUID()
    /// Where the user found the file. Only its copy is restored.
    let url: URL
    let database: String
    let tools: ToolCheck
    private(set) var phase = Phase.reading

    var options = RestoreOptions()
    var typedName = "" { didSet { isNameWrong = false } }
    /// The user confirmed with a name that is not the one of the database.
    private(set) var isNameWrong = false

    @ObservationIgnored private let services: TransferServices
    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private let transfers: Transfers
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(url: URL, database: String, services: TransferServices, context: WorkspaceContext, transfers: Transfers) {
        self.url = url
        self.database = database
        self.services = services
        self.context = context
        self.transfers = transfers
        tools = ToolCheck(dumps: services.dumps)
    }

    /// With what is allowed in it now, which may have changed since the sheet opened.
    var connection: ConnectionConfig { context.connection }
    /// The database as the window names it.
    var databaseTitle: String { connection.databaseLabel(database) }

    // MARK: Reading

    func read() {
        reading = Task {
            do {
                let copy = try await Self.copy(url, with: services.copies, close: services.close)
                if !Task.isCancelled { await inspect(copy) }
            } catch {
                if !Task.isCancelled { phase = .unreadable(Failure(error)) }
            }
        }
    }

    private func inspect(_ copy: any RestoreCopy) async {
        do {
            let inspection = try await Self.inspect(copy, with: services.dumps)
            guard !Task.isCancelled else { return }
            if let mismatch = mismatch(of: inspection) { return phase = .unreadable(mismatch) }
            phase = .ready(inspection, copy)
            checkTools()
        } catch {
            let isAboutTheFile = if case DBError.file = error { true } else { false }
            guard !Task.isCancelled else { return }
            // Without its tool, nobody can read this format. That it could never be restored here comes first.
            guard !isAboutTheFile, Self.isPostgresArchive(copy) else { return phase = .unreadable(Failure(error)) }
            if let mismatch = mismatch(of: DumpInspection(format: .postgresCustom)) { return phase = .unreadable(mismatch) }
            let isMissing = await lacksTool(for: copy)
            if !Task.isCancelled { phase = isMissing ? .needsTool(copy) : .unreadable(Failure(error)) }
        }
    }

    private static func isPostgresArchive(_ copy: any RestoreCopy) -> Bool { (try? DumpReader(copy.file).read(upTo: 5)) == Data("PGDMP".utf8) }

    private func lacksTool(for copy: any RestoreCopy) async -> Bool {
        tools.start(restoring: copy, as: .postgresCustom, of: target)
        await tools.finish()
        return tools.problem(with: .postgresCustom) != nil
    }

    @concurrent
    private static func inspect(_ copy: any RestoreCopy, with dumps: any DumpProviding) async throws -> DumpInspection {
        // The descriptor is only valid while the copy lives.
        defer { withExtendedLifetime(copy) {} }
        return try await dumps.inspect(copy.file)
    }

    @concurrent
    private static func copy(_ url: URL, with copies: any RestoreCopying, close: @Sendable (FileDescriptor) -> Void) async throws -> any RestoreCopy {
        let file: FileDescriptor
        do {
            // Without waiting: opening a pipe would never end.
            file = try FileDescriptor.open(url.path(percentEncoded: false), .readOnly, options: [.nonBlocking, .closeOnExec])
        } catch let error as Errno { throw DBError.file("The file could not be opened: \(error.description).") }
        defer { close(file) }
        return try await copies.copy(file)
    }

    /// Why the file is not for this server.
    private func mismatch(of inspection: DumpInspection) -> Failure? {
        let engine = connection.engine, isKnown = connection.dumpFormats.contains(inspection.format)
        guard !isKnown || (inspection.engine ?? engine) != engine else { return nil }
        let service = connection.serviceKind.displayName
        if let reason = engine.missingDumpsReason { return Failure(reason) }
        // The right engine, and a service that cannot take a file.
        if inspection.format == .sqliteDatabase, engine == .sqlite {
            return Failure("It is a SQLite database, and \(service) only takes SQL.", detail: "Add the file as a connection, dump it as SQL, and restore that dump here.")
        }
        let origin = inspection.engine ?? Engine.allCases.first { DumpFormat.supported(by: $0).contains(inspection.format) }
        return Failure("It is a dump of \(origin?.displayName ?? "another server"), and this connection is \(service).")
    }

    private var target: ConnectionConfig { connection.forDump(of: database) }

    /// Asks again too: the user may have installed what was missing. Then the same copy is read, and nobody has to choose the file twice.
    func checkTools() {
        switch phase {
        // The app itself runs the statements of an SQL file (DMP-10), so that needs no tools.
        case .ready(let inspection, let copy): if inspection.format != .sql { tools.start(restoring: copy, as: inspection.format, of: target) }
        case .needsTool(let copy):
            guard !tools.isChecking else { return }
            reading = Task {
                guard await !lacksTool(for: copy), !Task.isCancelled else { return }
                phase = .reading
                await inspect(copy)
            }
        case .reading, .unreadable: break
        }
    }

    var toolProblem: String? {
        switch phase {
        case .ready(let inspection, _): tools.problem(with: inspection.format)
        case .needsTool: tools.problem(with: .postgresCustom)
        case .reading, .unreadable: nil
        }
    }

    func stop() {
        reading?.cancel()
        tools.stop()
    }

    // MARK: Confirmation

    /// MongoDB and Redis have nothing of the kind in their dumps.
    var hasOwnership: Bool { connection.engine.hasOwners }

    /// In some engines an SQL file runs as it is, so it replaces only what the file itself drops. And some files have only rows, with nothing to put
    /// in the place of a table.
    var canReplace: Bool {
        guard case .ready(let inspection, _) = phase else { return false }
        return inspection.canReplace && connection.engine.replacesExisting(with: inspection.format)
    }

    /// The file drops, empties or changes something, whatever the options say.
    var dropsByItself: Bool { if case .ready(let inspection, _) = phase { inspection.isDestructive } else { false } }

    /// The file has rows for tables that it does not create.
    var addsRows: Bool { if case .ready(let inspection, _) = phase { inspection.addsRows } else { false } }

    /// Data is lost, so one Return too many must not do it.
    var isDestructive: Bool { if case .ready = phase { dropsByItself || options.replacesExisting } else { false } }

    /// What the safe mode asks for (QRY-5).
    var gate: SafeModeGate {
        guard case .ready = phase else { return .allowed }
        var dangers: [String] = []
        if dropsByItself { dangers.append("The file deletes or changes data that is already there.") }
        if options.replacesExisting {
            dangers.append(connection.engine == .redis ? "The keys that the file has too are replaced. This cannot be undone."
                : "What “\(databaseTitle)” has with the same names is deleted first.")
        }
        return .decision(for: StatementAssessment(kind: .write, statementCount: 1, isDestructive: isDestructive, warnings: dangers.map { StatementWarning(severity: .danger, message: $0) }),
                         mode: connection.safeMode)
    }

    var asksForName: Bool { connection.environment == .production }
    var needsCommandKey: Bool { asksForName || gate != .allowed }

    var canConfirm: Bool {
        if case .refused = gate { return false }
        guard case .ready = phase else { return false }
        return toolProblem == nil && !transfers.isRestoring
    }

    func confirm() {
        guard canConfirm, case .ready(let inspection, let copy) = phase else { return }
        guard !asksForName || typedName.trimmingCharacters(in: .whitespaces) == databaseTitle else { return isNameWrong = true }
        transfers.restore(inspection, from: copy, options: options, database: database, url: url)
    }
}
