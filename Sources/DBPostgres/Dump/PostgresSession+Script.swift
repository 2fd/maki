import DBCore
import DBLanguage
import Foundation
import Synchronization

/// Runs an SQL file, one statement per request, as `psql` does with the output of `pg_dump` (DMP-10).
extension PostgresSession {
    /// Everything in one transaction, unless the file has something that does not work inside one (DMP-9).
    func restoreScript(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions,
                       _ progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        progress(DumpProgress(current: "Checking the file", totalBytes: input.size))
        // Before the server gets anything, also if somebody already read the file: what stops a restore must not depend on that.
        let script = try await work { try await SQLScriptInspector.inspect(input, dialect: .postgres) }
        guard script.refusals.isEmpty else {
            throw DBError.unsupported((script.refusals.prefix(5) + ["Nothing was restored."]).joined(separator: "\n"))
        }
        guard !options.replacesExisting || script.dump.isDestructive else {
            throw DBError.unsupported("""
                An SQL file only runs the statements that it has, and this one drops nothing, so it cannot replace what exists. Restore it without \
                that option, or make the dump with its structure in the custom format. Nothing was restored.
                """)
        }
        let connection = try await readyForDump()
        let source = try ScriptSource(input)
        let total = inspection.objects.isEmpty ? script.dump.objects.count : inspection.objects.count
        var run = ScriptRun(source: source, options: options, isAtomic: script.fitsInOneTransaction, origin: inspection,
                            meter: ProgressMeter(total: total > 0 ? total : nil, size: input.size, progress))
        if options.replacesExisting { run.warnings.append("Only what the file itself drops was replaced.") }
        do {
            try await start(&run, on: connection)
            while let item = try await work({ try source.next() }) { try await take(item, &run, on: connection) }
            try await finish(&run, on: connection)
        } catch {
            await reset(connection)
            throw run.explained(error)
        }
        await reset(connection)
        return run.report
    }

    // MARK: Steps

    private func start(_ run: inout ScriptRun, on connection: PostgresConnection) async throws {
        // The reader of the file starts with these strings. A dump also sets the rest, but not every file is one.
        _ = try await self.run("SET standard_conforming_strings = on; SET client_min_messages = warning; SET statement_timeout = 0", on: connection)
        if let encoding = connection.unreadableEncoding { throw DBError.unsupported(PostgresEncoding.refusal(encoding, in: "The connection")) }
        if run.isAtomic { _ = try await self.run("BEGIN", on: connection) }
    }

    private func take(_ item: SQLScriptItem, _ run: inout ScriptRun, on connection: PostgresConnection) async throws {
        if let refusal = item.refusal { throw DBError.unsupported(refusal) }
        switch item {
        case .clientCommand: break
        case .statement(let statement): try await send(statement, rows: nil, &run, on: connection)
        case .copy(let statement):
            let rows = CopyRows(run.source) { [meter = run.meter] in meter.advance(to: $0) }
            try await send(statement, rows: rows, &run, on: connection)
            guard rows.hasStarted else { throw DBError.protocolViolation("Line \(statement.line): the server did not ask for the rows of \(statement.summary).") }
        case .copyData, .copyEnd: throw DBError.protocolViolation("The server ended a COPY before it got all of its rows.")
        }
    }

    private func send(_ statement: SQLScriptStatement, rows: CopyRows?, _ run: inout ScriptRun, on connection: PostgresConnection) async throws {
        guard try run.shouldSend(statement, server) else { return }
        run.enter(statement)
        if run.needsTriggers { run.triggers = try await insertTriggers(on: connection) }
        // In one transaction, nothing stays if the connection drops.
        var request = Request(try FrontendMessage.query(statement.bytes), rowLimit: 0, mayHaveEffects: !run.isAtomic)
        request.rows = rows
        let response: Response
        do { response = try await exchange(request, on: connection) } catch { throw run.failure(error, at: statement) }
        if let failure = rows?.failure { throw failure }
        guard rows != nil || !response.hasClientCopy else {
            throw DBError.unsupported("Line \(statement.line): \(statement.summary) reads data instead of restoring it.")
        }
        if let report = response.error { throw run.failure(report, at: statement) }
        run.note(response.results, of: statement)
        if connection.transaction == .idle { run.kept = run.ran }

        // Otherwise the file and the server would not agree on where the next strings end, and a string could run as a statement.
        run.hasStandardStrings = statement.standardStrings ?? run.hasStandardStrings
        guard connection.hasStandardStrings == run.hasStandardStrings else {
            throw DBError.unsupported("""
                Line \(statement.line): \(statement.summary) changes standard_conforming_strings in a way that \(AppIdentity.appName) cannot follow.
                """)
        }
        if let encoding = connection.unreadableEncoding {
            throw DBError.unsupported(PostgresEncoding.refusal(encoding, in: "From line \(statement.line) on, the file"))
        }
        guard !run.isAtomic || connection.transaction == .open else {
            throw DBError.protocolViolation("Line \(statement.line): \(statement.summary) ended the transaction of the restore.")
        }
    }

    private func finish(_ run: inout ScriptRun, on connection: PostgresConnection) async throws {
        run.meter.enter(nil, completed: run.relations.count)
        guard run.isAtomic else {
            if connection.transaction != .idle {
                let undone = run.ran - run.kept
                run.warnings.append("The file does not end its last transaction, so the server undid the last \(undone == 1 ? "statement" : "\(undone) statements").")
            }
            return
        }
        do {
            // The answer to a COMMIT that did not work is `ROLLBACK`.
            guard try await self.run("COMMIT", on: connection, mayHaveEffects: true).last?.tag == "COMMIT" else {
                throw DBError.conflict("The server rolled back the transaction at its end.")
            }
        } catch DBError.outcomeUnknown {
            throw DBError.outcomeUnknown("The connection dropped before the server confirmed the restore. Either everything was restored, or nothing.")
        }
    }
}

// MARK: How it goes

private struct ScriptRun {
    let source: ScriptSource
    let options: RestoreOptions
    let isAtomic: Bool
    /// Where the file comes from, to explain errors.
    let origin: DumpInspection
    let meter: ProgressMeter

    var hasStandardStrings = true
    var ran = 0
    /// The statements that no error can undo.
    var kept = 0
    var rows = 0
    /// What the file created or filled.
    var relations: Set<String> = []
    /// What it filled without creating it.
    private var filled: Set<String> = [], created: Set<String> = []
    /// The ones that the database had before the first rows for a table that it already had.
    var triggers: InsertTriggers?
    var needsTriggers: Bool { triggers == nil && !filled.isEmpty }
    var warnings: [String] = []
    private var skippedOwnership = 0, hiddenWarnings = 0

    /// A file can have as many names as it wants.
    private static let maximumRelations = 200_000
    private static let maximumWarnings = 50

    init(source: ScriptSource, options: RestoreOptions, isAtomic: Bool, origin: DumpInspection, meter: ProgressMeter) {
        self.source = source
        self.options = options
        self.isAtomic = isAtomic
        self.origin = origin
        self.meter = meter
    }

    mutating func shouldSend(_ statement: SQLScriptStatement, _ server: ServerIdentity) throws -> Bool {
        if isAtomic, let step = statement.transactionStep {
            guard step != .other else {
                throw DBError.unsupported("Line \(statement.line): this \(statement.verb) does not work inside the transaction of the restore.")
            }
            return false
        }
        if options.skipsOwnership, statement.isAboutOwnership {
            skippedOwnership += 1
            return false
        }
        // Newer tools ask for what this server already does.
        guard statement.verb == "SET", statement.bytes.count < 200,
              let setting = SettingName(assignedBy: String(decoding: statement.bytes, as: UTF8.self)) else { return true }
        return !server.missingSettings.contains(setting.name)
    }

    mutating func enter(_ statement: SQLScriptStatement) {
        if let relation = statement.relation, relations.count < Self.maximumRelations {
            relations.insert(relation)
            if statement.verb == "CREATE" { created.insert(relation) } else if !created.contains(relation) { filled.insert(relation) }
        }
        meter.enter((statement.relation ?? statement.summary).forDisplay(limit: 200), completed: max(0, relations.count - 1), offset: statement.offset)
    }

    mutating func note(_ results: [StatementResult], of statement: SQLScriptStatement) {
        ran += 1
        for result in results {
            if ["INSERT", "COPY"].contains(statement.verb), let count = result.affectedRows { rows = rows.addingReportingOverflow(count).partialValue }
            for notice in result.notices where !["NOTICE:", "INFO:", "LOG:", "DEBUG:"].contains(where: notice.hasPrefix) {
                guard warnings.count < Self.maximumWarnings else { hiddenWarnings += 1; continue }
                warnings.append("Line \(statement.line), \(statement.summary): \(notice)".forDisplay(limit: 500))
            }
        }
    }

    var report: DumpReport {
        var texts = warnings
        if hiddenWarnings > 0 { texts.append("There are \(hiddenWarnings) more warnings like these.") }
        if skippedOwnership > 0 { texts.append(PostgresSession.ownershipWarning) }
        if let warning = triggers?.warning({ filled.contains("\($0).\($1)") || ($2 && filled.contains($1)) }) { texts.append(warning) }
        meter.finish(completed: relations.count)
        return DumpReport(objects: relations.count, items: rows, bytes: meter.size, warnings: texts)
    }

    // MARK: Errors

    /// The error of the server, with its place in the file.
    func failure(_ report: ServerReport, at statement: SQLScriptStatement) -> DBError {
        var position: Int?
        var error = report.error { position = $0; return nil }
        var place = "Line \(statement.line)"
        if let position {
            let (line, column) = statement.place(ofCharacter: position)
            place = "Line \(line), column \(column)"
        } else if case .some(let row) = Self.row(in: error.detail) {
            place = "Line \(statement.firstLineOfRows + row - 1)"
        }
        error.message = "\(place), \(statement.summary.forDisplay(limit: 200)): \(error.message)"
        return .server(error)
    }

    /// The connection failed.
    func failure(_ error: any Error, at statement: SQLScriptStatement) -> any Error {
        let place = " It was at line \(statement.line), \(statement.summary.forDisplay(limit: 200))."
        return switch error {
        case DBError.outcomeUnknown(let message): DBError.outcomeUnknown(message + place)
        case DBError.connection(let message): DBError.connection(message.asSentence + place)
        default: error
        }
    }

    /// “COPY users, line 2, column id: "x"”: the row that the server did not accept.
    private static func row(in detail: String?) -> Int? {
        guard let context = detail?.split(separator: "\n").last(where: { $0.hasPrefix("COPY ") }), let mark = context.range(of: ", line ") else { return nil }
        return Int(context[mark.upperBound...].prefix { $0.isASCII && $0.isNumber }).flatMap { $0 > 0 ? $0 : nil }
    }

    /// Adds what the error leaves in the database.
    func explained(_ error: any Error) -> any Error {
        guard let error = error as? DBError else { return error }
        let result = kept == 0 ? "Nothing was restored."
            : "The first \(kept == 1 ? "statement stays" : "\(kept) statements stay") in the database, "
                + "because the file has some that do not work inside a transaction."
        func add(_ message: String) -> String { "\(message.asSentence) \(result)" }
        switch error {
        case .server(var reason):
            reason.message = add(reason.message)
            return DBError.server(reason)
        case .connection(let message): return DBError.connection(add(message))
        case .unsupported(let message): return DBError.unsupported(add(message))
        case .conflict(let message): return DBError.conflict(add(message))
        case .protocolViolation(let message): return DBError.protocolViolation(add(message))
        case .file(let message): return DBError.file(add(message))
        case .outcomeUnknown(let message) where !isAtomic: return DBError.outcomeUnknown(add(message))
        default: return error
        }
    }
}

/// Says where a restore is, a few times per second. The session and the one that sends rows use it.
private final class ProgressMeter: Sendable {
    private struct State {
        var last: DumpProgress
        var reported: ContinuousClock.Instant?
    }

    let size: Int64
    private let state: Mutex<State>
    private let handler: DumpProgressHandler
    private static let interval = Duration.milliseconds(100)

    init(total: Int?, size: Int64, _ handler: @escaping DumpProgressHandler) {
        self.size = size
        self.handler = handler
        state = Mutex(State(last: DumpProgress(totalObjects: total, totalBytes: size)))
    }

    func enter(_ name: String?, completed: Int, offset: Int64? = nil) {
        change { progress in
            progress.current = name
            progress.completedObjects = completed
            progress.bytes = offset ?? progress.bytes
        }
    }

    func advance(to offset: Int64) { change { $0.bytes = offset } }

    func finish(completed: Int) {
        change(isLast: true) { progress in
            progress = DumpProgress(completedObjects: completed, totalObjects: completed, bytes: progress.totalBytes ?? 0, totalBytes: progress.totalBytes)
        }
    }

    private func change(isLast: Bool = false, _ body: (inout DumpProgress) -> Void) {
        let progress = state.withLock { state -> DumpProgress? in
            body(&state.last)
            let now = ContinuousClock.now
            guard isLast || state.reported.map({ now - $0 >= Self.interval }) ?? true else { return nil }
            state.reported = now
            return state.last
        }
        if let progress { handler(progress) }
    }
}
