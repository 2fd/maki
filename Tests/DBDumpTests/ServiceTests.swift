import DBCore
import Foundation
import Synchronization
import System
import Testing
@testable import DBDump
@testable import DBPostgres

/// The rules of every dump and restore, with sessions that do what each test says.
@Suite(.timeLimit(.minutes(1))) struct ServiceTests {
    private static let engines: [(engine: Engine, format: DumpFormat)] = [(.postgres, .postgresCustom), (.postgres, .sql), (.mysql, .sql), (.mongodb, .mongoArchive), (.redis, .redisKeys)]
    private static let report = DumpReport(objects: 1, items: 2, bytes: 5, warnings: ["one"])

    private func dump(_ sessions: StubSessions, _ request: DumpRequest = DumpRequest(format: .sql), _ config: ConnectionConfig = makeConfig(.mysql), to file: ScratchFile? = nil,
                      free: Int64? = nil, progress: ProgressLog = ProgressLog()) async throws -> DumpReport {
        let file = try file ?? ScratchFile()
        return try await DumpService.test(sessions, free: free).dump(request, of: config, to: file, progress: progress.handler)
    }

    private func restore(_ sessions: StubSessions, _ content: Data, _ config: ConnectionConfig, _ options: RestoreOptions = RestoreOptions(), progress: ProgressLog = ProgressLog(),
                         tools: PostgresTools = PostgresTools()) async throws -> DumpReport {
        try await DumpService.test(sessions, tools: tools).restore(try ScratchFile(content), into: config, options: options, progress: progress.handler)
    }

    // MARK: Availability

    @Test func onlyPostgresNeedsTools() async throws {
        let empty = try ScratchFolder(), folder = try ScratchFolder(), sessions = StubSessions()
        for tool in ["pg_dump", "pg_restore"] { try folder.add(tool: tool, version: "17.5") }
        for (engine, format) in Self.engines {
            #expect(await DumpService.test(sessions, tools: folder.tools).availability(of: format, for: makeConfig(engine)) == .available)
            let missing = await DumpService.test(sessions, tools: empty.tools).availability(of: format, for: makeConfig(engine))
            guard engine == .postgres else { #expect(missing == .available); continue }
            guard case .unavailable(let reason) = missing else { return #expect(Bool(false)) }
            #expect(reason.contains("pg_dump is not on this Mac") && reason.contains("brew install postgresql@"))
        }
        #expect(sessions.log.configs.isEmpty)
    }

    /// Through the protocol, as the rest of the app asks.
    @Test func aRestoreNeedsOnlyWhatReadsItsFile() async throws {
        let folder = try ScratchFolder(), service: any DumpProviding = DumpService.test(StubSessions(), tools: folder.tools), archive = try ScratchFile(Samples.archive)
        try folder.add(tool: "pg_dump", version: "17.5")
        for content in [Data(Samples.postgres.utf8), Data(), Data("PGDMP".utf8)] {
            let file = try ScratchFile(content)
            #expect(await service.availability(restoring: file.descriptor, for: makeConfig(.postgres)) == .available)
        }
        guard case .unavailable(let reason) = await service.availability(restoring: archive.descriptor, for: makeConfig(.postgres)) else { return #expect(Bool(false)) }
        #expect(reason.hasPrefix("pg_restore is not on this Mac"))
        // Nobody should install something for a file that is for another server.
        #expect(await service.availability(restoring: archive.descriptor, for: makeConfig(.mysql)) == .available)
        try folder.add(tool: "pg_restore", version: "16.4")
        guard case .unavailable(let old) = await service.availability(restoring: archive.descriptor, for: makeConfig(.postgres)) else { return #expect(Bool(false)) }
        #expect(old.hasPrefix("This needs pg_restore 17 or later"))

        let other = try ScratchFolder()
        try other.add(tool: "pg_restore", version: "17.5")
        try archive.descriptor.seek(offset: 3, from: .start)
        let restorer: any DumpProviding = DumpService.test(StubSessions(), tools: other.tools)
        #expect(await restorer.availability(restoring: archive.descriptor, for: makeConfig(.postgres)) == .available)
        #expect(try archive.position == 3)
        guard case .unavailable = await restorer.availability(of: .sql, for: makeConfig(.postgres)) else { return #expect(Bool(false)) }
    }

    @Test func enginesHaveTheirOwnFormats() async throws {
        let service = DumpService.test(StubSessions())
        #expect(await service.availability(of: .sql, for: makeConfig(.memcached)) == .unavailable("Memcached has no dumps, because its servers do not list all their keys."))
        #expect(await service.availability(of: .redisKeys, for: makeConfig(.postgres)) == .unavailable("PostgreSQL has no dumps in this format, but in the custom format of pg_dump or SQL."))
        let sessions = StubSessions()
        #expect(try await failure { try await dump(sessions, DumpRequest(format: .postgresCustom)) } == .unsupported("MySQL has no dumps in this format, but in SQL."))
        #expect(sessions.log.configs.isEmpty)
    }

    // MARK: Dump

    @Test(arguments: engines.indices) func aDumpHasAReadOnlySessionOfItsOwn(index: Int) async throws {
        let (engine, format) = Self.engines[index], file = try ScratchFile("before "), progress = ProgressLog()
        try file.descriptor.seek(offset: 0, from: .end)
        let request = DumpRequest(format: format, objects: engine == .redis ? nil : [ObjectRef(name: "users")], content: .dataOnly)
        let sessions = StubSessions { work in
            guard case .dump(request, let output, let progress) = work else { throw DBError.cancelled }
            progress(DumpProgress(current: "users", bytes: 5))
            // The driver forgets to send the last bytes.
            try output.write("dump.")
            return Self.report
        }
        #expect(try await dump(sessions, request, makeConfig(engine), to: file, progress: progress) == Self.report)
        #expect(sessions.log.configs == [makeConfig(engine)].map { var config = $0; config.id = sessions.log.configs[0].id; return config })
        #expect(sessions.log.purposes == [.agent(readOnly: true)] && sessions.log.works == 1 && sessions.log.closes == 1)
        #expect(try file.text == "before dump.")
        #expect(progress.all == [DumpProgress(current: "Connecting"), DumpProgress(current: "users", bytes: 5)])
    }

    @Test func theFileMustBeARegularOne() async throws {
        let (reading, writing) = try FileDescriptor.pipe(), sessions = StubSessions()
        defer { try? reading.close(); try? writing.close() }
        #expect(try await failure { try await DumpService.test(sessions).dump(DumpRequest(format: .sql), of: makeConfig(.mysql), to: writing) { _ in } }
            == .file("A dump can only be written to a regular file."))
        #expect(sessions.log.configs.isEmpty)
    }

    /// A driver that ends well with bytes that did not reach the disk.
    @Test func aFileThatCannotBeWrittenIsAnError() async throws {
        let sessions = StubSessions { work in
            if case .dump(_, let output, _) = work { try output.write("x") }
            return Self.report
        }
        let folder = try ScratchFolder()
        try folder.add(tool: "x", version: "1")
        let locked = try FileDescriptor.open(FilePath("\(folder.path)/x"), .readOnly)
        defer { try? locked.close() }
        let error = try await failure { try await DumpService.test(sessions).dump(DumpRequest(format: .sql), of: makeConfig(.mysql), to: locked) { _ in } }
        #expect(error.localizedDescription.hasPrefix("The file could not be written"))
        #expect(sessions.log.closes == 1)
    }

    // MARK: Restore

    @Test func aRestoreInspectsTheFileAgain() async throws {
        let content = Data(Samples.mysql.utf8), options = RestoreOptions(replacesExisting: true, skipsOwnership: false), progress = ProgressLog()
        let sessions = StubSessions { work in
            guard case .restore(let inspection, let input, options, _) = work else { throw DBError.cancelled }
            #expect(inspection.engine == .mysql && inspection.objects == ["users"])
            #expect(try input.offset == 0 && input.read(exactly: Int(input.size)) == content)
            return Self.report
        }
        #expect(try await restore(sessions, content, makeConfig(.mysql), options, progress: progress) == Self.report)
        #expect(sessions.log.purposes == [.agent(readOnly: false)] && sessions.log.closes == 1)
        let size = Int64(content.count)
        #expect(progress.all == [DumpProgress(current: "Checking the file", totalBytes: size), DumpProgress(current: "Connecting", totalBytes: size)])
    }

    @Test func everyFileIsOnlyForItsEngine() async throws {
        let files: [(engines: [Engine], content: Data)] = [
            ([.postgres], Data(Samples.postgres.utf8)), ([.mysql], Data(Samples.mysql.utf8)), ([.redis], Data(Samples.redis.utf8)), ([.mongodb], try Samples.mongo()),
            // Any of them could be right.
            ([.postgres, .mysql, .sqlite], Data("CREATE TABLE a (b int);".utf8)),
        ]
        for (engines, content) in files {
            for engine in Engine.allCases {
                let sessions = StubSessions()
                guard !engines.contains(engine) else {
                    _ = try await restore(sessions, content, makeConfig(engine))
                    #expect(sessions.log.works == 1)
                    continue
                }
                let message = try await failure { try await restore(sessions, content, makeConfig(engine)) }.localizedDescription
                // Nobody reaches a server for this.
                #expect(sessions.log.configs.isEmpty)
                if let reason = engine.missingDumpsReason { #expect(message == reason); continue }
                #expect(message.hasPrefix("The file is a") && message.hasSuffix("this connection is to \(engine.displayName). Nothing was restored."), "\(message)")
            }
        }
        // Without its tools too.
        let folder = try ScratchFolder()
        #expect(try await failure { try await restore(StubSessions(), Samples.archive, makeConfig(.mysql), tools: folder.tools) }
            == .unsupported("The file is a dump of PostgreSQL, and this connection is to MySQL. Nothing was restored."))
    }

    /// The driver gets the statements as its own server reads them.
    @Test(arguments: [Engine.postgres, .mysql]) func theServerDecidesWhatAnUnknownFileMeans(engine: Engine) async throws {
        let sessions = StubSessions { work in
            guard case .restore(let inspection, _, _, _) = work else { throw DBError.cancelled }
            #expect(inspection.engine == engine)
            return Self.report
        }
        _ = try await restore(sessions, Data("CREATE TABLE a (b int);".utf8), makeConfig(engine))
        let refused = try await failure { try await restore(sessions, Data("CREATE TABLE a (b int);\n\\! ls\n".utf8), makeConfig(.postgres)) }
        #expect(refused.localizedDescription.contains("\\! is a command") && sessions.log.works == 1)
    }

    // MARK: Database

    /// Without a name, each server would choose one.
    @Test func theDatabaseIsAlwaysKnown() async throws {
        for engine in [Engine.postgres, .mysql, .mongodb] {
            for name in [nil, ""] {
                let sessions = StubSessions(), format = DumpFormat.supported(by: engine)[0], config = makeConfig(engine, database: name)
                #expect(try await failure { try await dump(sessions, DumpRequest(format: format), config) } == .unsupported("Choose a database first."))
                #expect(try await failure { try await restore(sessions, Data(Samples.mysql.utf8), config) } == .unsupported("Choose a database first."))
                #expect(sessions.log.configs.isEmpty)
            }
        }
        // It is the number 0.
        _ = try await dump(StubSessions(), DumpRequest(format: .redisKeys), makeConfig(.redis, database: nil))
    }

    // MARK: Ends

    @Test(arguments: [true, false]) func theSessionClosesAfterAnError(isDump: Bool) async throws {
        let sessions = StubSessions { _ in throw DBError.outcomeUnknown("12 rows are there.") }
        #expect(try await failure { try await isDump ? dump(sessions) : restore(sessions, Data(Samples.mysql.utf8), makeConfig(.mysql)) } == .outcomeUnknown("12 rows are there."))
        #expect(sessions.log.closes == 1)
    }

    @Test(arguments: [true, false]) func theSessionClosesAfterACancellation(isDump: Bool) async throws {
        let sessions = StubSessions { _ in
            try await Task.sleep(for: .seconds(60))
            return Self.report
        }
        let work = Task { try await isDump ? dump(sessions) : restore(sessions, Data(Samples.mysql.utf8), makeConfig(.mysql)) }
        try await waitUntil { sessions.log.works == 1 }
        work.cancel()
        #expect(try await failure { try await work.value } == .cancelled)
        #expect(sessions.log.closes == 1)
    }

    /// Redis answers with what it did until then, and that is not an error (DMP-9).
    @Test func aReportOfACancelledRestoreStays() async throws {
        let sessions = StubSessions { _ in
            try? await Task.sleep(for: .seconds(60))
            return Self.report
        }
        let work = Task { try await restore(sessions, Data(Samples.redis.utf8), makeConfig(.redis)) }
        try await waitUntil { sessions.log.works == 1 }
        work.cancel()
        #expect(try await work.value == Self.report)
        #expect(sessions.log.closes == 1)
    }

    @Test func aConnectionThatFailsIsAnError() async throws {
        let sessions = StubSessions(opening: { throw DBError.authentication("no") })
        #expect(try await failure { try await dump(sessions) } == .authentication("no"))
        #expect(sessions.log.works == 0 && sessions.log.closes == 0)
    }

    @Test func aSessionWithoutDumpsSaysSo() async throws {
        let sessions = StubSessions(canDump: false)
        #expect(try await failure { try await dump(sessions) } == .unsupported("This connection does not offer dumps."))
        #expect(sessions.log.closes == 1)
    }

    /// Nobody knows what the text of an error that is not of this app has (CON-9).
    @Test func otherErrorsDoNotTellTheirText() async throws {
        struct Leak: LocalizedError { var errorDescription: String? { "postgres://ana:s3cret@db" } }
        let sessions = StubSessions { _ in throw Leak() }
        let error = try await failure { try await dump(sessions) }
        #expect(!"\(error)".contains("s3cret") && error.localizedDescription.hasSuffix("Try again."))
        #expect(try await failure { try await dump(StubSessions { _ in throw ServerError(message: "no", code: "1") }) } == .server(ServerError(message: "no", code: "1")))
    }
}
