import DBCore
import Darwin
import Foundation
import Synchronization
import System
import Testing
@testable import DBAgent

/// Dumps that agents ask for, from the client to the file (DMP-3, DMP-4, DMP-13).
struct DumpPipelineTests {
    private let folder = TemporaryFolder().create()

    private func target(_ name: String = "shop.dump") throws -> OpenFile { try OpenFile(folder.path + name, "", O_WRONLY) }

    @Test func anApprovedDumpIsWrittenOnceExactlyAsShown() async throws {
        let harness = Harness(), file = try target(), steps = Recorder<AgentProgress>()
        async let reply = harness.dump(.dump(objects: ["users", "sales.\"Big orders\"", "users"], content: .dataOnly), to: file.file, onProgress: steps.add)
        let request = try await harness.authority.window.question()
        let path = kernelPath(file.path)
        let dump = DumpRequest(format: .postgresCustom, objects: [ObjectRef(name: "users"), ObjectRef(schema: "sales", name: "Big orders")], content: .dataOnly)
        #expect(request.operation == .dump(dump, path: path))
        #expect(request.database == "shop" && request.access == .readOnly && request.reason == "To test")
        #expect(request.assessment == StatementAssessment(kind: .read, statementCount: 1, warnings: [
            StatementWarning(severity: .caution, message: "The file will have all the data of these objects. Whoever asked for it can read it."),
        ]))
        #expect(harness.dumps.started.isEmpty)
        #expect(harness.dumps.asked.map(\.format) == [.postgresCustom])

        try await harness.authority.approve()
        #expect(try await reply == AgentTransfer(path: path, format: .postgresCustom, bytes: 6, objects: 2, items: 30))
        #expect(file.contents == "a dump")
        #expect(harness.dumps.started == [.dump(dump)])
        #expect(harness.dumps.configs == [request.connection])
        #expect(harness.sessions.opened.isEmpty)
        #expect(Array(steps.values.prefix(2)) == [.waitingForApproval, .running])

        let record = try await harness.outcome()
        #expect(record.outcome == .succeeded(rows: 30))
        #expect(record.operation == request.operation && record.id == request.id && record.connectionID == request.connection.id)
        #expect(record.transfer == AgentTransfer(path: path, format: .postgresCustom, bytes: 6, objects: 2, items: 30))
        #expect(record.wasAnswered && record.duration != nil)
        #expect(harness.audit.arrived.withLock { $0 } == [.running, .succeeded(rows: 30)])
    }

    /// APR-8: everything that decides what is copied, and where.
    @Test func theApprovalIsForThisDump() {
        let connection = Harness.connection()
        func digest(_ operation: AgentOperation, id: UUID, database: String = "shop") -> Data {
            ApprovalRequest(id: id, receivedAt: .now, expiresAt: .now, peer: StubInspector.peer, connection: connection, database: database, operation: operation, access: .readOnly,
                            assessment: StatementAssessment(kind: .read, statementCount: 1), reason: nil, rowLimit: 1).digest
        }
        let id = UUID(), object = ObjectRef(name: "a")
        let source = RestoreSource(path: "/a", size: 1, contents: .init(sha256: "00", inspection: DumpInspection(format: .sql)))
        var other = source, changed = source
        other.contents?.sha256 = "01"
        changed.contents?.inspection.isDestructive = true
        let operations: [AgentOperation] = [
            .dump(DumpRequest(format: .sql), path: "/a"), .dump(DumpRequest(format: .postgresCustom), path: "/a"), .dump(DumpRequest(format: .sql), path: "/b"),
            .dump(DumpRequest(format: .sql, objects: [object]), path: "/a"), .dump(DumpRequest(format: .sql, content: .dataOnly), path: "/a"), .dump(nil, path: "/a"),
            .restore(source, options: RestoreOptions()), .restore(other, options: RestoreOptions()), .restore(changed, options: RestoreOptions()),
            .restore(RestoreSource(path: "/b", size: 1, contents: source.contents), options: RestoreOptions()), .restore(RestoreSource(path: "/a", size: 2, contents: source.contents), options: RestoreOptions()),
            .restore(source, options: RestoreOptions(replacesExisting: true)), .restore(source, options: RestoreOptions(skipsOwnership: false)),
        ]
        #expect(Set(operations.map { digest($0, id: id) }).count == operations.count)
        #expect(digest(operations[0], id: id) == digest(operations[0], id: id))
        #expect(digest(operations[0], id: id) != digest(operations[0], id: id, database: "other"))
        #expect(digest(operations[0], id: id) != digest(operations[0], id: UUID()))
    }

    @Test(arguments: [
        (Engine.postgres, DumpFormat?.none, DumpFormat.postgresCustom), (.postgres, .sql, .sql), (.postgres, .postgresCustom, .postgresCustom), (.mysql, nil, .sql), (.mysql, .sql, .sql),
        (.mongodb, nil, .mongoArchive), (.redis, nil, .redisKeys),
    ])
    func theFormatIsOneOfTheEngine(_ engine: Engine, _ asked: DumpFormat?, _ used: DumpFormat) async throws {
        let harness = Harness([Harness.connection(engine: engine)]), file = try target()
        harness.authority.approveAll()
        #expect(try await harness.dump(.dump(format: asked), to: file.file).format == used)
        #expect(harness.dumps.started == [.dump(DumpRequest(format: used))])
        #expect(harness.authority.window.questions[0].assessment.warnings.map(\.message) == ["The file will have all the data of the database. Whoever asked for it can read it."])
    }

    @Test func aDumpOfTheStructureSaysThatItHasNoData() async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        _ = try await harness.dump(.dump(content: .structureOnly), to: file.file)
        #expect(harness.authority.window.questions[0].assessment.warnings.map(\.message) == ["The file will have the structure, without the data. Whoever asked for it can read it."])
    }

    /// Nobody is asked about something that cannot be done.
    @Test(arguments: [
        (Engine.mysql, AgentJob.Operation.dump(format: .postgresCustom), String?("shop"), AgentErrorCode.unsupported, "MySQL has no dumps with that format. Its format is sql."),
        (.mongodb, .dump(format: .sql), "shop", .unsupported, "MongoDB has no dumps with that format. Its format is archive."),
        (.postgres, .dump(format: .redisKeys), "shop", .unsupported, "PostgreSQL has no dumps with that format. Its format is custom or sql."),
        (.memcached, .dump(), nil, .unsupported, "Memcached has no dumps, because its servers do not list all their keys."),
        (.redis, .dump(objects: ["users"]), "0", .unsupported, "Redis has keys, not tables. Its dump always has all of them."),
        (.redis, .dump(content: .structureOnly), "0", .unsupported, "Redis has keys, not tables. Its dump always has all of them."),
        (.mysql, .dump(), nil, .malformedRequest, "This connection has no default database. Choose one with --database."),
        (.postgres, .dump(), "", .malformedRequest, "This connection has no default database. Choose one with --database."),
        (.mysql, .dump(objects: ["other.users"]), "shop", .malformedRequest, "A dump has the tables of one database. Choose it with --database, and write the tables without it."),
        (.postgres, .dump(objects: ["a.b.c"]), "shop", .malformedRequest, "Write the object as name or schema.name. Quote names that have dots."),
        (.postgres, .dump(objects: []), "shop", .malformedRequest, "The list of objects is empty."),
        (.postgres, .dump(objects: ["a", ""]), "shop", .malformedRequest, "The name of an object is empty."),
        (.postgres, .dump(objects: ["a\u{202E}b"]), "shop", .malformedRequest, "The name of an object has invisible characters."),
        (.postgres, .dump(objects: Array(repeating: "a", count: 1_001)), "shop", .malformedRequest, "A dump can have at most 1000 objects, or the whole database."),
    ])
    func dumpsThatCannotBe(_ engine: Engine, _ operation: AgentJob.Operation, _ database: String?, _ code: AgentErrorCode, _ message: String) async throws {
        let harness = Harness([Harness.connection(engine: engine, database: database)]), file = try target()
        #expect(await failure { try await harness.dump(operation, to: file.file) } == AgentError(code, message))
        #expect(harness.authority.window.questions.isEmpty && harness.dumps.asked.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: [message]))
        #expect(harness.audit.records.map(\.operation) == [.dump(nil, path: kernelPath(file.path))])
    }

    @Test func theDatabaseCanBeAnotherOne() async throws {
        let harness = Harness([Harness.connection(engine: .mysql, database: nil)]), file = try target()
        harness.authority.approveAll()
        _ = try await harness.dump(.dump(objects: ["reports.sales"]), to: file.file, database: "reports")
        #expect(harness.authority.window.questions.map(\.database) == ["reports"])
        #expect(harness.dumps.configs.map(\.database) == ["reports"] && harness.dumps.asked.map(\.config.database) == ["reports"])
        #expect(harness.dumps.started == [.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "sales")]))])

        let redis = Harness([Harness.connection(engine: .redis, database: nil)]), keys = try target("keys")
        redis.authority.approveAll()
        _ = try await redis.dump(to: keys.file)
        #expect(redis.authority.window.questions.map(\.database) == ["0"])
    }

    /// The user of MongoDB is in the database of the connection.
    @Test(arguments: [
        ("reports", [:], false, "shop"), ("shop", [:], false, nil), ("reports", ["authsource": "admin"], false, nil), ("reports", [:], true, nil),
    ] as [(String, [String: String], Bool, String?)])
    func mongoStillFindsTheUser(_ database: String, _ options: [String: String], _ usesSRV: Bool, _ source: String?) async throws {
        var connection = Harness.connection(engine: .mongodb)
        (connection.options, connection.usesSRV) = (options, usesSRV)
        let harness = Harness([connection]), file = try target()
        harness.authority.approveAll()
        _ = try await harness.dump(to: file.file, database: database)
        #expect(harness.dumps.configs.map(\.database) == [database])
        #expect(harness.dumps.configs[0].options["authSource"] == source)
        // What the user saw is the connection as it is.
        #expect(harness.authority.window.questions.map(\.connection.options) == [options])
    }

    /// DMP-5: with the way to get what is missing.
    @Test func whatIsMissingIsSaidBeforeAsking() async throws {
        let harness = Harness(), file = try target()
        harness.dumps.set(availability: .unavailable("pg_dump 17 is missing. Install it with “brew install libpq”."))
        #expect(await failure { try await harness.dump(to: file.file) } == AgentError(.unsupported, "pg_dump 17 is missing. Install it with “brew install libpq”."))
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: ["pg_dump 17 is missing. Install it with “brew install libpq”."]))
        #expect(harness.audit.records.map(\.operation) == [.dump(DumpRequest(format: .postgresCustom), path: kernelPath(file.path))])
    }

    /// DMP-4: what was left out.
    @Test func warningsReachTheRequester() async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            DumpReport(objects: 1, bytes: 9, warnings: ["No permission to read secret\u{1B}[2J."] + (0..<99).map { "warning \($0)" } + [String(repeating: "x", count: 100_000)])
        }
        let transfer = try await harness.dump(to: file.file)
        #expect(transfer.items == nil && transfer.warnings.count == 21)
        #expect(transfer.warnings.first == "No permission to read secret [2J." && transfer.warnings.last == "81 more notices were left out.")
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: nil)])
        #expect(harness.audit.records.map(\.transfer) == [transfer])
    }

    // MARK: Refusals, before and after the question

    @Test func aDeniedDumpWritesNothing() async throws {
        let harness = Harness(), file = try target()
        harness.authority.window.answer { _ in .denied(.deniedByUser) }
        #expect(await failure { try await harness.dump(to: file.file) }?.code == .denied)
        try await harness.expectNothingRan(.denied(.deniedByUser))
        #expect(file.contents == "")
    }

    @Test func theUsualRefusals() async throws {
        let file = try target()
        let paused = Harness(policy: AgentPolicy(isPaused: true)), locked = Harness(isLocked: true), off = Harness([Harness.connection(access: .off)])
        #expect(await failure { try await paused.dump(to: file.file) }?.code == .agentAccessPaused)
        locked.lock.window.answer { _ in .deniedByUser }
        #expect(await failure { try await locked.dump(to: file.file) }?.code == .appLocked)
        #expect(await failure { try await off.dump(to: file.file) }?.code == .connectionNotFound)
        for harness in [paused, locked, off] {
            #expect(harness.dumps.asked.isEmpty && harness.dumps.started.isEmpty && harness.authority.window.questions.isEmpty)
            #expect(harness.audit.records.map(\.operation) == [.dump(nil, path: kernelPath(file.path))])
        }
        let expiring = Harness(policy: AgentPolicy(approvalTimeout: 0.1))
        #expect(await failure { try await expiring.dump(to: file.file) }?.code == .expired)
        try await expiring.expectNothingRan(.denied(.expired))
    }

    @Test(arguments: [DenialReason.connectionChanged, .appLocked, .agentAccessPaused])
    func changesWhileItWaitsStopIt(_ reason: DenialReason) async throws {
        let harness = Harness(), file = try target()
        async let reply = failure { try await harness.dump(to: file.file) }
        _ = try await harness.authority.window.question()
        switch reason {
        case .appLocked: harness.lock.set(isLocked: true)
        case .agentAccessPaused: harness.policies.change { $0.isPaused = true }
        default: harness.directory.change("shop") { $0.hosts = [HostPort(host: "evil.example", port: 5432)] }
        }
        try await harness.authority.approve()
        #expect(await reply == AgentError(reason))
        try await harness.expectNothingRan(.denied(reason))
    }

    enum Change: CaseIterable, Sendable { case moved, deleted, replaced, written }

    /// The user approved a place, and a file with nothing in it.
    @Test(arguments: Change.allCases) func aFileThatChangesWhileItWaitsIsNotUsed(_ change: Change) async throws {
        let harness = Harness(), file = try target(), other = folder.path + "other"
        async let reply = failure { try await harness.dump(to: file.file) }
        _ = try await harness.authority.window.question()
        switch change {
        case .moved: #expect(rename(file.path, other) == 0)
        case .deleted: #expect(unlink(file.path) == 0)
        case .replaced:
            #expect(rename(file.path, other) == 0)
            try Data().write(to: URL(filePath: file.path))
        case .written: try file.file.writeAll(Data("mine".utf8))
        }
        try await harness.authority.approve()
        let error = AgentError(.invalidFile, "The file was moved, deleted or written while the request waited. Nothing was dumped.")
        #expect(await reply == error)
        try await harness.expectNothingRan(.failed(message: error.message))
        #expect(harness.audit.records.map(\.wasAnswered) == [true])
        if change == .written { #expect(file.contents == "mine") }
    }

    // MARK: Failures

    /// What the server says before the first byte may be about the login (D7).
    @Test(arguments: [
        (DBError.server(ServerError(message: "relation \"x\" does not exist", code: "42P01")), true, AgentErrorCode.serverError, "relation \"x\" does not exist"),
        (.server(ServerError(message: "no entry for user \"root\" at db.internal.example", code: "28000")), false, .serverError, "no entry for user \"<user>\" at <server>"),
        (.connection("db.internal.example went away"), false, .connectionFailed, "Could not connect to the server. The details are in the activity of \(AppIdentity.appName)."),
        (.connection("db.internal.example went away"), true, .connectionFailed, "The connection to the server was lost."),
        (.authentication("password of root"), false, .connectionFailed, "The server rejected the credentials of the connection. The details are in the activity of \(AppIdentity.appName)."),
        (.outcomeUnknown("cut"), true, .connectionFailed, "The connection to the server was lost."), (.cancelled, true, .serverError, "The dump was cancelled."),
        (.unsupported("The tool is too old."), false, .unsupported, "The tool is too old."),
        (.file("There is not enough space on the disk."), true, .fileError, "There is not enough space on the disk."),
    ])
    func failuresHaveStableCodes(_ error: DBError, _ hasStarted: Bool, _ code: AgentErrorCode, _ message: String) async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, file, progress in
            try file.writeAll(Data("half of".utf8))
            if hasStarted { progress(DumpProgress(bytes: 7)) }
            throw error
        }
        let reply = try #require(await failure { try await harness.dump(to: file.file) })
        #expect(reply.code == code && reply.message == message)
        #expect(!"\(reply)".contains("db.internal.example") && !"\(reply)".contains("root"))
        let record = try await harness.outcome()
        guard case .failed(let log) = record.outcome else { return #expect(Bool(false), "\(record.outcome)") }
        #expect(!log.contains("db.internal.example") && record.transfer == nil)
        // Nobody can take the half of a dump for a whole one.
        #expect(file.contents == "")
    }

    @Test func aDumpHasNoLimitUnlessItIsAskedFor() async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        let error = await failure { try await harness.dump(to: file.file, timeout: .milliseconds(150)) }
        #expect(error == AgentError(.timeout, "The dump was stopped after 150 milliseconds."))
        #expect(harness.dumps.ended == 1)
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: "The time limit passed.")])
    }

    // MARK: While it runs

    @Test func theRequesterHearsHowItGoes() async throws {
        let harness = Harness(), file = try target(), news = Recorder<DumpProgress>()
        harness.authority.approveAll()
        let mayEnd = Mutex(false)
        harness.dumps.onDump { _, _, progress in
            // Much more often than anybody can read.
            for number in 0..<10_000 { progress(DumpProgress(current: "t\u{1B}[2J" + String(repeating: "x", count: 1_000), completedObjects: number, totalObjects: 10_000, bytes: Int64(number))) }
            try await eventually("the test saw it") { mayEnd.withLock { $0 } }
            return DumpReport(objects: 1, bytes: 1)
        }
        async let reply = harness.dump(to: file.file) { step in
            guard case .transferring(let progress) = step else { return }
            news.add(progress)
            // The same news again, so that a slow server can be told from an app that hangs.
            if news.values.count(where: { $0.bytes == 9_999 }) > 1 { mayEnd.withLock { $0 = true } }
        }
        _ = try await reply
        let heard = news.values
        #expect(heard.count < 1_000)
        #expect(heard.last?.completedObjects == 9_999 && heard.last?.totalObjects == 10_000)
        #expect(heard.allSatisfy { ($0.current ?? "").count <= 201 && !($0.current ?? "").contains("\u{1B}") })
    }

    /// The server has to stop too, and nothing is left in the file.
    @Test func leavingStopsTheDump() async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        let stopped = Mutex(false)
        harness.dumps.onDump { _, file, _ in
            try file.writeAll(Data("half".utf8))
            do { try await Task.sleep(for: .seconds(60)) } catch {
                stopped.withLock { $0 = true }
                throw DBError.cancelled
            }
            return DumpReport(objects: 0, bytes: 0)
        }
        let dump = Task { try await harness.dump(to: file.file) }
        try await eventually("it is running") { file.contents == "half" }
        dump.cancel()
        await #expect(throws: CancellationError.self) { try await dump.value }
        let record = try await harness.outcome()
        #expect(record.outcome == .failed(message: "It was running when the requester left or \(AppIdentity.appName) quit. Cancelled"))
        #expect(stopped.withLock { $0 } && file.contents == "")
        await harness.server.stop()
    }

    /// It stays connected but takes nothing, so the news about the dump fill the socket.
    @Test func aRequesterThatDoesNotListenStopsTheDump() async throws {
        let harness = Harness(limits: .init(reply: .milliseconds(150))), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, progress in
            var count = Int64(0)
            while true {
                count += 1
                progress(DumpProgress(current: String(repeating: "x", count: 200), bytes: count))
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let (near, far) = connectedPair()
        // The buffers of a socket take the news of some minutes.
        var room = Int32(1_024)
        let client = FrameChannel(owning: near)
        setsockopt(near, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        await harness.server.serve(far)
        setsockopt(far, SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        try await client.send(Data(#"{"type":"hello","version":4}"#.utf8))
        _ = try await client.receive()
        try await client.send(Data(#"{"type":"dump","connection":"shop"}"#.utf8), with: file.file)
        let record = try await harness.outcome()
        guard case .failed(let log) = record.outcome else { return #expect(Bool(false), "\(record.outcome)") }
        #expect(log.hasPrefix("It was running when the requester left"))
        #expect(harness.dumps.ended == 1)
    }

    @Test func aDumpIsStoppedWithTheApp() async throws {
        let harness = Harness(), file = try target()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        async let reply = failure { try await harness.dump(to: file.file) }
        try await eventually("it is running") { !harness.dumps.started.isEmpty }
        await harness.server.stop()
        #expect(harness.dumps.ended == 1)
        #expect(await reply?.code == .appUnreachable)
    }

    /// The approval of a dump and its end cross with statements, which do not wait for it.
    @Test func statementsRunMeanwhile() async throws {
        let harness = Harness(), file = try target(), mayEnd = Mutex(false)
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try await eventually("the query ends") { mayEnd.withLock { $0 } }
            return DumpReport(objects: 0, bytes: 0)
        }
        async let dump = harness.dump(to: file.file)
        try await eventually("it is running") { !harness.dumps.started.isEmpty }
        _ = try await harness.query()
        mayEnd.withLock { $0 = true }
        _ = try await dump
    }
}
