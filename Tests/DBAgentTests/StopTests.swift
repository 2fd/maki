import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// The user stops a request in the app (DMP-11), and whoever sent it is still there to hear it.
struct StopTests {
    private let app = AppIdentity.appName
    private let folder = TemporaryFolder().create()

    private func target() throws -> OpenFile { try OpenFile(folder.path + "a.dump.partial", nil, O_WRONLY | O_CREAT) }
    private func source() throws -> OpenFile {
        _ = try OpenFile(folder.path + "a.dump", "a dump", O_RDONLY)
        return try OpenFile(folder.path + "a.dump", nil, O_RDONLY)
    }

    /// Stops the only request once `isTime`.
    private func stop(_ harness: Harness, when isTime: @escaping @Sendable () async -> Bool) async throws {
        try await eventually("it is time to stop it", isTime)
        harness.broker.cancel(try #require(harness.authority.window.questions.last).id)
    }

    // MARK: Before anything is sent

    @Test func oneThatWaitsForTheUserIsDenied() async throws {
        let harness = Harness(), query = harness.start()
        try await stop(harness) { harness.authority.window.openCount == 1 }
        #expect(await failure { try await query.value } == AgentError(.denied, "The user denied the request."))
        try await harness.expectNothingRan(.denied(.deniedByUser))
        #expect(harness.audit.records[0].wasAnswered && harness.audit.records[0].stop == nil)
        #expect(harness.authority.window.openCount == 0)
    }

    @Test func oneThatConnectsNeverRuns() async throws {
        let harness = Harness(), query = harness.start()
        harness.sessions.onOpen { try await Task.sleep(for: .seconds(60)) }
        try await harness.authority.approve()
        try await stop(harness) { !harness.sessions.opened.isEmpty }
        #expect(await failure { try await query.value } == AgentError(.stoppedByUser, "The user stopped the statement in \(app) before it ran."))
        #expect(await harness.sessions.opened[0].session.executed.isEmpty)
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: "The user stopped it before it ran.")])
        #expect(harness.audit.records.map(\.stop) == [.init()] && harness.audit.records[0].wasAnswered)
    }

    /// The app stops it in the moment of the approval, before the broker heard of it.
    @Test func theApprovalAndTheStopCross() async throws {
        let harness = Harness(), broker = harness.broker
        harness.authority.window.answer { request in
            broker.cancel(request.id)
            return .approved(digest: request.digest)
        }
        #expect([.denied, .stoppedByUser].contains(await failure { try await harness.query() }?.code))
        #expect(harness.sessions.opened.isEmpty && harness.audit.records.allSatisfy(\.wasAnswered))
    }

    // MARK: While it runs

    enum Reply: Sendable { case fails(DBError), rows }

    @Test(arguments: [
        ("SELECT 1", Reply.fails(.cancelled), AgentErrorCode?.some(.stoppedByUser)), ("SELECT 1", .fails(.outcomeUnknown("Cut.")), .stoppedByUser), ("SELECT 1", .fails(.connection("Cut.")), .stoppedByUser),
        // The rows arrived anyway, and the user does not want the agent to have them.
        ("SELECT 1", .rows, .stoppedByUser),
        ("DELETE FROM t WHERE id = 1", .fails(.cancelled), .stoppedByUser), ("DELETE FROM t WHERE id = 1", .fails(.outcomeUnknown("Cut.")), .outcomeUnknown), ("DELETE FROM t WHERE id = 1", .fails(.connection("Cut.")), .outcomeUnknown),
        // In a transaction, stopping it undoes all of it.
        ("DELETE FROM t WHERE id = 1; DELETE FROM u WHERE id = 1", .fails(.cancelled), .stoppedByUser),
        // It was too late, and the change is done.
        ("DELETE FROM t WHERE id = 1", .rows, nil), ("DELETE FROM t WHERE id = 1", .fails(.server(ServerError(message: "No."))), .serverError),
    ])
    func aStatement(_ statement: String, _ reply: Reply, _ code: AgentErrorCode?) async throws {
        let harness = Harness([Harness.writable]), isRunning = Mutex(false)
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in
            isRunning.withLock { $0 = true }
            try? await Task.sleep(for: .seconds(60))
            guard case .fails(let error) = reply else { return [ResultSet(columns: [ResultColumn(name: "secret")], rows: [[.text("x")]])] }
            throw error
        }
        let query = harness.start(statement)
        try await stop(harness) { isRunning.withLock { $0 } }
        let error = await failure { try await query.value }
        #expect(error?.code == code, "\(String(describing: error))")
        let record = try #require(harness.audit.records.only)
        switch code {
        case .stoppedByUser:
            #expect(error == AgentError(.stoppedByUser, "The user stopped the statement in \(app)."))
            guard case .failed(let log) = record.outcome else { return #expect(Bool(false), "\(record.outcome)") }
            #expect(record.stop == .init() && log.hasPrefix("The user stopped it."))
        case .outcomeUnknown:
            #expect(error?.message == "The user stopped the statement in \(app). It may have run, all of it or a part. Do not send it again unless the user asks for it.")
            guard case .outcomeUnknown(let log) = record.outcome else { return #expect(Bool(false), "\(record.outcome)") }
            #expect(record.stop == .init() && log.hasPrefix("The user stopped it."))
        default: #expect(record.stop == nil)
        }
        #expect(await harness.sessions.opened[0].session.closeCount == 1)
    }

    @Test func aDumpLeavesNothing() async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, file, progress in
            try file.writeAll(Data("half".utf8))
            progress(DumpProgress(bytes: 4))
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        async let reply = failure { try await harness.dump(to: file.file) }
        try await stop(harness) { file.contents == "half" }
        #expect(await reply == AgentError(.stoppedByUser, "The user stopped the dump in \(app)."))
        #expect(file.contents == "" && harness.dumps.ended == 1)
        guard case .failed = harness.audit.records.only?.outcome else { return #expect(Bool(false), "\(harness.audit.records)") }
        #expect(harness.audit.records[0].stop == .init() && harness.audit.records[0].transfer == nil)
    }

    /// What `makisql` says, and with which code.
    @Test func theToolSaysWhoStoppedIt() async throws {
        let harness = Harness(), path = folder.path + "b.dump"
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        async let running = runTool(["dump", "shop", "--output", path], client: harness.client)
        try await stop(harness) { !harness.dumps.started.isEmpty }
        let run = try await running
        #expect(run.code == 3 && run.output.isEmpty && folder.names == [])
        #expect(try run.error().code == "stopped_by_user" && run.error().message == "The user stopped the dump in \(app).")
    }

    @Test func aRestoreMayLeaveAPart() async throws {
        let harness = Harness([Harness.writable]), file = try source()
        harness.authority.approveAll()
        harness.dumps.onRestore { _, _, progress in
            progress(DumpProgress(completedObjects: 3, totalObjects: 9, bytes: 1))
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        async let reply = failure { try await harness.restore(from: file.file) }
        try await stop(harness) { !harness.dumps.started.isEmpty }
        #expect(await reply == AgentError(.outcomeUnknown, "The user stopped the restore in \(app). Part of it may be in the database. Do not send it again unless the user asks for it.",
                                          reasons: ["It had finished 3 of 9 objects."]))
        let record = try #require(harness.audit.records.only)
        #expect(record.stop == .init() && record.outcome == .outcomeUnknown(message: "The user stopped it. Unexpected error (CancellationError)."))
    }

    /// Redis answers with what it did until then, and the log keeps it.
    @Test func aRestoreThatKnowsWhatItDidSaysIt() async throws {
        let harness = Harness([Harness.connection(engine: .redis, access: .readWrite)]), file = try source(), notes = ["3 of 9 keys were restored and stay."]
        harness.authority.approveAll()
        harness.dumps.onInspect { _ in DumpInspection(format: .redisKeys, engine: .redis, items: 9) }
        harness.dumps.onRestore { _, _, _ in
            try? await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, items: 3, bytes: 1, warnings: notes)
        }
        async let reply = failure { try await harness.restore(from: file.file) }
        try await stop(harness) { !harness.dumps.started.isEmpty }
        let error = await reply
        #expect(error?.code == .outcomeUnknown && error?.reasons == notes)
        #expect(harness.audit.records.map(\.stop) == [.init(notes: notes)])
    }

    // MARK: Only that one

    @Test func theOthersGoOn() async throws {
        let harness = Harness(), mayEnd = Mutex(false), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try await eventually("it may end") { mayEnd.withLock { $0 } }
            return DumpReport(objects: 1, bytes: 1)
        }
        // They are equal in everything but the identifier.
        let dumps = (0..<2).map { _ in Task { try await harness.dump(to: file.file) } }
        try await eventually("both run") { harness.dumps.started.count == 2 }
        harness.broker.cancel(UUID())
        let stopped = harness.authority.window.questions[0].id
        harness.broker.cancel(stopped)
        try await eventually("one ends") { harness.audit.records.contains { $0.outcome != .running } }
        mayEnd.withLock { $0 = true }
        for dump in dumps { _ = await dump.result }
        #expect(harness.audit.records.first { $0.id == stopped }?.stop == .init())
        #expect(harness.audit.records.first { $0.id != stopped }?.outcome == .succeeded(rows: nil))
        // It is over, so nobody hears this.
        for question in harness.authority.window.questions { harness.broker.cancel(question.id) }
        #expect(harness.audit.records.count == 2)
    }

    // MARK: The log

    /// SEC-3: also when the request ends before the panel shows it.
    @Test func theLogHasTheDatabase() async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: 20, maximumQueueLength: 1)), first = harness.start()
        _ = try await harness.authority.window.question()
        #expect(await failure { try await harness.query(database: "reports") }?.code == .queueFull)
        #expect(harness.audit.records.map(\.database) == ["reports"])
        try await harness.authority.approve()
        _ = try await first.value
        #expect(harness.audit.records.map(\.database) == ["reports", "shop"])
        #expect(await failure { try await harness.query("DELETE FROM t") }?.code == .blockedByPolicy)
        #expect(harness.audit.records.last?.database == nil)
    }

    /// An entry of an older version has none of this.
    @Test func recordsSurviveTheTrip() throws {
        var record = AuditRecord(id: UUID(), date: Date(timeIntervalSince1970: 0), peer: StubInspector.peer, connectionID: nil, connectionName: "Shop", database: "shop", operation: .schema(object: nil), reason: nil,
                                 outcome: .running, duration: nil, stop: .init(notes: ["a"]))
        #expect(try JSONDecoder().decode(AuditRecord.self, from: JSONEncoder().encode(record)) == record)
        (record.database, record.stop) = (nil, nil)
        let old = try JSONEncoder().encode(record)
        #expect(!String(decoding: old, as: UTF8.self).contains("database"))
        #expect(try JSONDecoder().decode(AuditRecord.self, from: old) == record)
    }
}
