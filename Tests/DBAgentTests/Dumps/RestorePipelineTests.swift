import CryptoKit
import DBCore
import Darwin
import Foundation
import Synchronization
import System
import Testing
@testable import DBAgent

/// Restores that agents ask for: from the copy of the file to the database (D4, DMP-6, DMP-13).
struct RestorePipelineTests {
    private static let text = "CREATE TABLE users (id int);"
    private let folder = TemporaryFolder().create()

    private func source(_ text: String = Self.text, _ mode: Int32 = O_RDONLY) throws -> OpenFile { try OpenFile(folder.path + "old.dump", text, mode) }
    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    @Test(arguments: [true, false]) func anApprovedRestoreRunsWhatWasShown(clones: Bool) async throws {
        let harness = Harness([Harness.writable], clones: clones), file = try source(Self.text, O_RDWR), steps = Recorder<AgentProgress>()
        let options = RestoreOptions(replacesExisting: false, skipsOwnership: false)
        async let reply = harness.restore(options, from: file.file, onProgress: steps.add)
        let request = try await harness.authority.window.question()
        let path = kernelPath(file.path)
        let inspection = DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", database: "old", objects: ["public.users"])
        let shown = RestoreSource(path: path, size: Int64(Self.text.utf8.count), contents: .init(sha256: hash(Self.text), inspection: inspection))
        #expect(request.operation == .restore(shown, options: options))
        #expect(request.access == .readWrite && request.database == "shop")
        #expect(request.assessment == StatementAssessment(kind: .write, statementCount: 1, warnings: [
            StatementWarning(severity: .caution, message: "Runs everything in the file, not only what \(AppIdentity.appName) can list."),
            StatementWarning(severity: .info, message: "Restores the owners and the permissions too."),
        ]))
        #expect(harness.dumps.inspected == [Data(Self.text.utf8)] && harness.dumps.started.isEmpty)
        #expect(harness.dumps.askedToRestore.map(\.database) == ["shop"] && harness.dumps.asked.isEmpty)

        // The agent changes the file while the user reads.
        try file.file.writeAll(toAbsoluteOffset: 0, Data("DROP DATABASE shop; --".utf8))
        try await harness.authority.approve()
        #expect(try await reply == AgentTransfer(path: path, format: .postgresCustom, bytes: Int64(Self.text.utf8.count), objects: 1, items: 5))
        #expect(harness.dumps.started == [.restore(Data(Self.text.utf8), options)])
        #expect(Array(steps.values.prefix(3)) == [.readingFile, .waitingForApproval, .running])
        #expect(harness.copies.names == [])

        let record = try await harness.outcome()
        #expect(record.outcome == .succeeded(rows: 5) && record.operation == request.operation && record.wasAnswered)
        #expect(harness.audit.arrived.withLock { $0 } == [.running, .succeeded(rows: 5)])
    }

    // MARK: Before the copy

    /// D4, and nothing is read: a file can be large, and this costs nothing to send.
    @Test func withoutWriteAccessNothingIsAskedNorCopied() async throws {
        let harness = Harness(), file = try source()
        let error = await failure { try await harness.restore(from: file.file) }
        #expect(error == AgentError(.blockedByPolicy, "Agents can only read from this connection, and nothing was restored.", reasons: ["A restore writes data."]))
        try await harness.expectNothingRan(.blocked(reasons: ["A restore writes data."]))
        #expect(harness.audit.records.map(\.operation) == [.restore(RestoreSource(path: kernelPath(file.path), size: Int64(Self.text.utf8.count)), options: RestoreOptions())])
        #expect(harness.copies.names == nil && harness.dumps.inspected.isEmpty && harness.authority.window.questions.isEmpty)
    }

    @Test func nothingIsCopiedWhileTheAppDoesNotAttend() async throws {
        let file = try source(), connections = [Harness.writable]
        let paused = Harness(connections, policy: AgentPolicy(isPaused: true)), locked = Harness(connections, isLocked: true), memcached = Harness([Harness.connection(engine: .memcached, access: .readWrite)])
        #expect(await failure { try await paused.restore(from: file.file) }?.code == .agentAccessPaused)
        #expect(await failure { try await paused.restore(on: "unknown", from: file.file) }?.code == .agentAccessPaused)
        async let waiting = failure { try await locked.restore(from: file.file) }
        _ = try await locked.lock.window.question()
        #expect(locked.copies.names == nil)
        locked.lock.window.answer(0, .deniedByUser)
        #expect(await waiting?.code == .appLocked)
        #expect(await failure { try await memcached.restore(from: file.file) }?.code == .unsupported)
        for harness in [paused, locked, memcached] { #expect(harness.copies.names == nil && harness.dumps.inspected.isEmpty) }
    }

    // MARK: What the file has

    @Test(arguments: [
        (DumpInspection(format: .mongoArchive, engine: .mongodb), "The file is a dump of MongoDB, and this connection is PostgreSQL."),
        (DumpInspection(format: .redisKeys), "The file is a dump of Redis, and this connection is PostgreSQL."),
        (DumpInspection(format: .sql, engine: .mysql), "The file is a dump of MySQL, and this connection is PostgreSQL."),
    ])
    func aDumpOfAnotherEngineIsRefused(_ inspection: DumpInspection, _ message: String) async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.dumps.onInspect { _ in inspection }
        #expect(await failure { try await harness.restore(from: file.file) } == AgentError(.invalidFile, message))
        try await harness.expectNothingRan(.blocked(reasons: [message]))
        #expect(harness.authority.window.questions.isEmpty && harness.copies.names == [])
        // The log says which file it was.
        guard case .restore(let logged, _) = harness.audit.records[0].operation else { return #expect(Bool(false)) }
        #expect(logged.contents == .init(sha256: hash(Self.text), inspection: inspection))
    }

    @Test(arguments: [
        (DBError.unsupported("The file is not a dump that this app knows."), "The file is not a dump that this app knows."),
        (.file("The file is cut: it ends before it should."), "The file is cut: it ends before it should."),
        (.syntax(message: "\\! is not allowed (line 3).", position: nil), "\\! is not allowed (line 3)."),
    ])
    func aFileThatCannotBeReadIsRefused(_ error: DBError, _ message: String) async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.dumps.onInspect { _ in throw error }
        #expect(await failure { try await harness.restore(from: file.file) } == AgentError(.invalidFile, message))
        try await harness.expectNothingRan(.blocked(reasons: [message]))
        #expect(harness.copies.names == [])
    }

    @Test func aFileThatIsTooLargeOrDoesNotFitIsRefused() async throws {
        let file = try source("", O_RDWR)
        #expect(ftruncate(file.file.rawValue, 60_000_000) == 0)
        let small = Harness([Harness.writable])
        #expect(await failure { try await small.restore(from: file.file) } == AgentError(.invalidFile, "The file has 60 MB, and \(AppIdentity.appName) restores files of up to 50 MB."))
        // The time that it would take does not fit in a message.
        #expect(ftruncate(file.file.rawValue, 5_000_000_000_000_000) == 0)
        #expect(await failure { try await small.restore(from: file.file) }?.message.hasPrefix("The file has 5 PB, ") == true)
        #expect(ftruncate(file.file.rawValue, 1_000) == 0)
        let full = Harness([Harness.writable], clones: false, freeSpace: 1_000)
        #expect(await failure { try await full.restore(from: file.file) } == AgentError(.invalidFile, "There is not enough space on the disk for a copy of the file."))
        #expect(small.dumps.inspected.isEmpty && full.dumps.inspected.isEmpty)
    }

    @Test func whatIsMissingIsSaidBeforeAsking() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        // What a dump needs is another thing.
        harness.dumps.set(availability: .unavailable("pg_dump is missing."))
        harness.dumps.set(restoreAvailability: .unavailable("pg_restore is missing."))
        #expect(await failure { try await harness.restore(from: file.file) } == AgentError(.unsupported, "pg_restore is missing."))
        try await harness.expectNothingRan(.blocked(reasons: ["pg_restore is missing."]))
    }

    /// The restore would refuse it after the approval.
    @Test(arguments: [(true, "then its rows are added to the ones that the tables already have."), (false, "then it fails if a name is taken.")])
    func whatCannotReplaceIsRefusedBeforeAsking(_ addsRows: Bool, _ end: String) async throws {
        let harness = Harness([Harness.writable]), file = try source(), message = "The file drops nothing, so it cannot replace what exists. It can be restored without --replace-existing: \(end)"
        harness.dumps.onInspect { _ in DumpInspection(format: .postgresCustom, engine: .postgres, objects: ["public.users"], canReplace: false, addsRows: addsRows) }
        #expect(await failure { try await harness.restore(RestoreOptions(replacesExisting: true), from: file.file) } == AgentError(.unsupported, message))
        try await harness.expectNothingRan(.blocked(reasons: [message]))
        #expect(harness.authority.window.questions.isEmpty)
        harness.authority.approveAll()
        _ = try await harness.restore(from: file.file)
    }

    /// DMP-10: the app runs these files by itself.
    @Test func anSQLFileNeedsNoTools() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.authority.approveAll()
        harness.dumps.set(restoreAvailability: .unavailable("pg_restore is missing."))
        harness.dumps.onInspect { _ in DumpInspection(format: .sql, engine: .postgres) }
        #expect(try await harness.restore(from: file.file).format == .sql)
    }

    @Test(arguments: [(true, false), (false, true), (true, true), (false, false)])
    func deletingDataIsAnnounced(_ fileDeletes: Bool, _ replaces: Bool) async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onInspect { _ in DumpInspection(format: .sql, isDestructive: fileDeletes, warnings: ["It creates a function in C."]) }
        _ = try await harness.restore(RestoreOptions(replacesExisting: replaces), from: file.file)
        let assessment = harness.authority.window.questions[0].assessment
        #expect(assessment.isDestructive == (fileDeletes || replaces) && assessment.kind == .write && !assessment.isAllowedReadOnly)
        let dangers = assessment.warnings.filter { $0.severity == .danger }.map(\.message)
        #expect(dangers == (fileDeletes ? ["The file deletes or changes data that is already there."] : []) + (replaces ? ["Replaces what the database already has."] : []))
        let cautions = assessment.warnings.filter { $0.severity == .caution }.map(\.message)
        #expect(cautions.suffix(2) == ["The file does not say which engine it is for.", "It creates a function in C."])
    }

    /// A file can say anything, and all of it goes to the window and to the log.
    @Test func whatTheFileSaysHasALimit() async throws {
        let harness = Harness([Harness.writable]), file = try source(), long = String(repeating: "é", count: 1_000_000)
        harness.authority.approveAll()
        harness.dumps.onInspect { _ in
            DumpInspection(format: .sql, source: long, database: long, objects: (0..<100_000).map { "t\($0)" } + [long], warnings: Array(repeating: long, count: 200), replacement: long)
        }
        _ = try await harness.restore(from: file.file)
        guard case .restore(let shown, _) = harness.authority.window.questions[0].operation, let inspection = shown.contents?.inspection else { return #expect(Bool(false)) }
        #expect(inspection.source?.count == 1_001 && inspection.database?.count == 1_001 && inspection.replacement?.count == 1_001 && inspection.objects.count == 1_000)
        #expect(inspection.warnings.count == 52 && inspection.warnings.suffix(2) == ["150 more warnings are not listed.", "99001 more objects are not listed."])
        #expect(harness.authority.window.questions[0].assessment.warnings.contains { $0.message == "99001 more objects are not listed." })
    }

    // MARK: Limits

    /// Each one has a copy, and nobody has to approve them.
    @Test func aFewRestoresAtTheSameTime() async throws {
        let harness = Harness([Harness.writable], policy: AgentPolicy(approvalTimeout: 20, maximumQueueLength: 100)), file = try source()
        let waiting = (0..<TransferDesk.maximumRestores).map { _ in Task { try await harness.restore(from: file.file) } }
        try await eventually("all wait") { await harness.broker.pendingRequests().first { _ in true } == TransferDesk.maximumRestores }
        for _ in 0..<10 { #expect(await failure { try await harness.restore(from: file.file) }?.code == .queueFull) }
        #expect(harness.dumps.inspected.count == TransferDesk.maximumRestores)
        // The other requests go on.
        let query = harness.start()
        try await eventually("it waits") { await harness.broker.pendingRequests().first { _ in true } == TransferDesk.maximumRestores + 1 }
        query.cancel()

        // Whoever leaves gives its place back.
        waiting[0].cancel()
        try await eventually("it is over") { await harness.broker.pendingRequests().first { _ in true } == TransferDesk.maximumRestores - 1 }
        await harness.broker.denyPending(.deniedByUser)
        for restore in waiting { _ = await restore.result }
        harness.authority.approveAll()
        for _ in 0..<(TransferDesk.maximumRestores * 2) { _ = try await harness.restore(from: file.file) }
        #expect(harness.copies.names == [])
    }

    // MARK: After the approval

    @Test func changesWhileItWaitsStopIt() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        async let reply = failure { try await harness.restore(from: file.file) }
        _ = try await harness.authority.window.question()
        harness.directory.change("shop") { $0.agentAccess = .readOnly }
        try await harness.authority.approve()
        #expect(await reply == AgentError(.connectionChanged))
        try await harness.expectNothingRan(.denied(.connectionChanged))
        #expect(harness.copies.names == [])
    }

    @Test func leavingWhileTheUserReadsClosesTheWindow() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        let restore = Task { try await harness.restore(from: file.file) }
        _ = try await harness.authority.window.question()
        restore.cancel()
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
        #expect(harness.authority.window.openCount == 0)
    }

    @Test func leavingWhileTheFileIsReadStopsIt() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.dumps.onInspect { _ in
            try await Task.sleep(for: .seconds(60))
            return DumpInspection(format: .sql)
        }
        let restore = Task { try await harness.restore(from: file.file) }
        try await eventually("it is read") { !harness.dumps.inspected.isEmpty }
        restore.cancel()
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
        #expect(harness.authority.window.questions.isEmpty)
    }

    /// Nobody knows how much of it the server kept.
    @Test func aRestoreThatIsCutHasAnUnknownResult() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onRestore { _, _, progress in
            progress(DumpProgress(current: "orders", completedObjects: 3, totalObjects: 9, bytes: 10))
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        let error = await failure { try await harness.restore(from: file.file, timeout: .milliseconds(100)) }
        #expect(error == AgentError(.outcomeUnknown, "The restore was stopped after 100 milliseconds. Part of it may be in the database. Check before you repeat it.",
                                    reasons: ["It had finished 3 of 9 objects."]))
        #expect(harness.audit.records.map(\.outcome) == [.outcomeUnknown(message: "The time limit passed.")])
        #expect(harness.dumps.ended == 1)

        let leaving = Task { try await harness.restore(from: file.file) }
        try await eventually("it is running") { harness.dumps.started.count == 2 }
        leaving.cancel()
        try await eventually("it is logged") { harness.audit.records.count { $0.outcome != .running } == 2 }
        guard case .outcomeUnknown(let log) = harness.audit.records[1].outcome else { return #expect(Bool(false), "\(harness.audit.records[1].outcome)") }
        #expect(log.hasPrefix("It was running when the requester left or \(AppIdentity.appName) quit."))
        #expect(harness.dumps.ended == 2)
    }

    /// Redis answers with what it did until it was stopped. That is not the restore that the user approved, although nothing failed.
    @Test func aRestoreThatStopsHalfwayIsNotComplete() async throws {
        let harness = Harness([Harness.connection(engine: .redis, access: .readWrite)]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onInspect { _ in DumpInspection(format: .redisKeys, engine: .redis, items: 9) }
        harness.dumps.onRestore { _, _, progress in
            progress(DumpProgress(current: "Keys", completedObjects: 3, totalObjects: 9, bytes: 10))
            try? await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, items: 3, bytes: 10, warnings: ["The restore was cancelled. 3 of 9 keys were restored and stay."])
        }
        #expect(await failure { try await harness.restore(from: file.file, timeout: .milliseconds(100)) }
            == AgentError(.outcomeUnknown, "The restore was stopped after 100 milliseconds. Part of it may be in the database. Check before you repeat it.",
                          reasons: ["The restore was cancelled. 3 of 9 keys were restored and stay."]))
        #expect(harness.audit.records.map(\.outcome) == [.outcomeUnknown(message: "The time limit passed.")])

        let leaving = Task { try await harness.restore(from: file.file) }
        try await eventually("it is running") { harness.dumps.started.count == 2 }
        leaving.cancel()
        try await eventually("it is logged") { harness.audit.records.count { $0.outcome != .running } == 2 }
        if case .outcomeUnknown = harness.audit.records[1].outcome {} else { #expect(Bool(false), "\(harness.audit.records[1].outcome)") }
        #expect(harness.audit.records.allSatisfy { $0.transfer == nil })
    }

    @Test(arguments: [
        // Before the first byte nothing can have changed.
        (DBError.connection("db.internal.example"), false, AgentErrorCode.connectionFailed), (.authentication("root"), false, .connectionFailed), (.timeout("db.internal.example"), false, .connectionFailed),
        (.connection("db.internal.example"), true, .outcomeUnknown), (.timeout("db.internal.example"), true, .outcomeUnknown), (.protocolViolation("db.internal.example"), true, .outcomeUnknown),
        (.outcomeUnknown("db.internal.example"), false, .outcomeUnknown), (.cancelled, true, .outcomeUnknown),
        // These are answers.
        (.server(ServerError(message: "duplicate key")), true, .serverError), (.file("It is cut."), true, .fileError), (.unsupported("No."), true, .unsupported),
    ])
    func failuresHaveStableCodes(_ error: DBError, _ hasStarted: Bool, _ code: AgentErrorCode) async throws {
        let harness = Harness([Harness.connection(engine: .mysql, access: .readWrite)]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onInspect { _ in DumpInspection(format: .sql, engine: .mysql) }
        harness.dumps.onRestore { _, _, progress in
            if hasStarted { progress(DumpProgress(completedObjects: 2, bytes: 1)) }
            throw error
        }
        let reply = try #require(await failure { try await harness.restore(from: file.file) })
        #expect(reply.code == code)
        #expect(!"\(reply)".contains("db.internal.example"))
        // DMP-9: this engine cannot undo it.
        if hasStarted { #expect(reply.reasons.last == "It had finished 2 objects.") }
        if hasStarted, code != .outcomeUnknown { #expect(reply.reasons.first == "What was restored before the error is still in the database.") }
        let outcome = try await harness.outcome().outcome
        if case .outcomeUnknown = outcome { #expect(code == .outcomeUnknown) } else { #expect(code != .outcomeUnknown) }
        #expect(harness.copies.names == [])
    }

    /// DMP-9: it depends on the service, and not on the engine.
    @Test(arguments: [
        (ConnectionService.file(SQLiteFile(path: "/notes.db")), nil), (.d1(D1Database(accountID: "a", databaseID: "b")), nil), (.libSQL, "A part of what was restored before the error may still be in the database."),
    ] as [(ConnectionService, String?)])
    func whatEachSQLiteKeeps(_ service: ConnectionService, _ reason: String?) async throws {
        let connection = ConnectionConfig(name: "Notes", engine: .sqlite, hosts: service.hasHost ? [HostPort(host: "db.acme.io", port: 443)] : [], alias: "notes", agentAccess: .readWrite, service: service)
        let harness = Harness([connection]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onInspect { _ in DumpInspection(format: .sql, engine: .sqlite) }
        harness.dumps.onRestore { _, _, progress in
            progress(DumpProgress(completedObjects: 2, bytes: 1))
            throw DBError.server(ServerError(message: "no such table"))
        }
        let reply = try #require(await failure { try await harness.restore(on: "notes", from: file.file) })
        #expect(reply.code == .serverError && reply.reasons.first == reason)
    }

    @Test func postgresUndoesARestoreThatFails() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onRestore { _, _, progress in
            progress(DumpProgress(completedObjects: 2, bytes: 1))
            throw DBError.server(ServerError(message: "duplicate key", code: "23505"))
        }
        #expect(await failure { try await harness.restore(from: file.file) } == AgentError(.serverError, "duplicate key", server: ServerError(message: "duplicate key", code: "23505")))
    }

    /// CLI-4: the difference between `5` and `7` for whoever asked.
    @Test func theClientKnowsIfItMayHaveRun() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onRestore { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        async let reply = failure { try await harness.restore(from: file.file) }
        try await eventually("it is running") { !harness.dumps.started.isEmpty }
        await harness.server.stop()
        #expect(await reply?.code == .outcomeUnknown)
    }

    @Test func leftoversAreDeletedWhenTheAppStarts() async throws {
        let harness = Harness()
        _ = harness.copies.create()
        try Data("old".utf8).write(to: harness.copies.url.appending(path: "left"))
        // The path is not valid, so the server does not start. It cleans first.
        await #expect(throws: AgentServerError.self) { try await harness.server.start(at: String(repeating: "x", count: 500)) }
        #expect(harness.copies.names == [])
    }
}
