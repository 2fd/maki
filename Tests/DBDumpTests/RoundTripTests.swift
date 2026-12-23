import DBCore
import DBLanguage
import Foundation
import System
import Testing
@testable import DBDump
@testable import DBPostgres

/// The whole way with the real drivers, against small servers in this process.
@Suite(.timeLimit(.minutes(1))) struct RoundTripTests {
    private let sessions = WatchedSessions()
    private var service: DumpService { .test(sessions, free: 1 << 30) }

    // MARK: Redis

    private static let keys: [Data: FakeRedis.Entry] = [
        Data("plain".utf8): .init(payload: Data([0, 5]) + Data("hello".utf8)), Data([0xFF, 0x0A, 0x22]): .init(payload: Data((0...255).map { UInt8($0) })),
        Data("later".utf8): .init(payload: Data([1]), expiresAt: 4_000_000_000_000),
    ]

    @Test func redis() async throws {
        let server = try await FakeRedis([3: Self.keys]), file = try ScratchFile(), service = service
        let dumped = try await service.dump(DumpRequest(format: .redisKeys), of: makeConfig(.redis, at: server.listener.endpoint, database: "3"), to: file)
        #expect(dumped.items == 3 && dumped.bytes == file.size)
        let inspection = try await service.inspect(file)
        #expect(inspection.items == 3 && inspection.database == "3" && inspection.source == "Redis 7.2.4")

        let target = makeConfig(.redis, at: server.listener.endpoint, database: "4")
        let restored = try await service.restore(file, into: target)
        #expect(restored.items == 3 && restored.warnings.isEmpty)
        #expect(server.databases[4] == Self.keys && server.databases[3] == Self.keys)
        #expect(try await service.restore(file, into: target).items == 0)
        #expect(try await service.restore(file, into: target, options: RestoreOptions(replacesExisting: true)).items == 3)
        #expect(sessions.purposes == [.agent(readOnly: true)] + Array(repeating: .agent(readOnly: false), count: 3))
        try await waitUntil { server.listener.openCount == 0 }
    }

    // MARK: MongoDB

    private static let users = FakeMongo.Collection(
        documents: [["_id": 1, "name": "Ana", "at": .timestamp(seconds: 7, increment: 1), "raw": .binary(Data([0, 255]), subtype: 0)], ["_id": 2, "list": [1, .null, .double(-0.5)]]],
        options: ["capped": true, "size": .int64(4096)], indexes: [["v": 2, "key": ["_id": 1], "name": "_id_"], ["v": 2, "key": ["name": 1], "name": "by_name", "unique": true]])
    private static let view = FakeMongo.Collection(options: ["viewOn": "users", "pipeline": [["$match": ["name": "Ana"]]]], indexes: [])

    @Test func mongoDB() async throws {
        let server = try await FakeMongo(["shop": ["users": Self.users, "anas": Self.view]], dataSize: .int64(200)), file = try ScratchFile(), service = service
        let dumped = try await service.dump(DumpRequest(format: .mongoArchive), of: makeConfig(.mongodb, at: server.listener.endpoint), to: file)
        #expect(dumped.objects == 2 && dumped.items == 2 && dumped.bytes == file.size)
        #expect(server.commands.contains("dbStats"))
        let inspection = try await service.inspect(file)
        #expect(Set(inspection.objects) == ["users", "anas"] && inspection.source == "MongoDB 8.0.4")

        let restored = try await service.restore(file, into: makeConfig(.mongodb, at: server.listener.endpoint, database: "copy"))
        #expect(restored.items == 2 && restored.warnings.isEmpty)
        #expect(server.databases["copy"]?["users"]?.documents == Self.users.documents)
        #expect(server.databases["copy"]?["users"]?.options == Self.users.options)
        #expect(server.databases["copy"]?["users"]?.indexes.compactMap { $0["name"] } == ["_id_", "by_name"])
        #expect(server.databases["copy"]?["anas"]?.options == Self.view.options)
        #expect(server.databases["shop"] == ["users": Self.users, "anas": Self.view])
        try await waitUntil { server.listener.openCount == 0 }
    }

    // MARK: MySQL

    @Test func mySQL() async throws {
        let server = try await FakeMySQL(), target = try await FakeMySQL(), file = try ScratchFile(), service = service
        let dumped = try await service.dump(DumpRequest(format: .sql), of: makeConfig(.mysql, at: server.listener.endpoint), to: file)
        #expect(dumped.objects == 1 && dumped.items == 2 && dumped.bytes == file.size)
        #expect(server.changes.isEmpty)
        let inspection = try await service.inspect(file)
        #expect(inspection.engine == .mysql && inspection.objects == ["users"] && inspection.database == "shop")

        let restored = try await service.restore(file, into: makeConfig(.mysql, at: target.listener.endpoint))
        #expect(restored.objects == 1 && restored.items == 2)
        #expect(target.changes.contains(FakeMySQL.Table().definition))
        #expect(target.changes.contains { $0.hasPrefix("INSERT INTO `users`") && $0.contains(#"'Ana; O\'Hara \\ 🦆\n'"#) && $0.contains("NULL") }, "\(target.changes)")
        for server in [server, target] { try await waitUntil { server.listener.openCount == 0 } }
    }

    /// MySQL does not undo anything, and the error says how far it got.
    @Test func aRestoreOfMySQLThatFailsSaysWhere() async throws {
        let target = try await FakeMySQL(failing: "INSERT"), service = service
        let error = try await failure { try await service.restore(try ScratchFile(Samples.mysql), into: makeConfig(.mysql, at: target.listener.endpoint)) }
        #expect(error.localizedDescription.contains("It stopped at line 11") && error.localizedDescription.contains("MySQL cannot undo that"), "\(error)")
        try await waitUntil { target.listener.openCount == 0 }
    }

    // MARK: PostgreSQL

    @Test func sqlOfPostgres() async throws {
        let server = try await FakePostgres(), service = service
        let restored = try await service.restore(try ScratchFile(Samples.postgres), into: makeConfig(.postgres, at: server.listener.endpoint))
        #expect(restored.objects == 1 && restored.items == 2)
        #expect(server.log.copied == Data("1\tana; it's\n2\t\\N\n".utf8))
        #expect(server.log.statements.contains("BEGIN") && server.log.statements.contains("COMMIT") && !server.log.statements.contains { $0.contains("OWNER TO") })
        try await waitUntil { server.log.goodbyes == 1 }
    }

    @Test func aRestoreOfPostgresThatFailsLeavesNothing() async throws {
        let server = try await FakePostgres(failing: "CREATE TABLE"), service = service
        let error = try await failure { try await service.restore(try ScratchFile(Samples.postgres), into: makeConfig(.postgres, at: server.listener.endpoint)) }
        guard case .server(let report) = error else { return #expect(Bool(false), "\(error)") }
        #expect(report.code == "42P07")
        #expect(server.log.statements.contains("ROLLBACK") && !server.log.statements.contains("COMMIT") && server.log.copied.isEmpty)
        try await waitUntil { server.log.goodbyes == 1 }
    }

    /// The tool connects to the app and writes the file itself, with the rows that the server sends through the connection of the session.
    @Test(arguments: [DumpFormat.postgresCustom, .sql]) func aDumpOfPostgresIsServedToItsTool(format: DumpFormat) async throws {
        let server = try await FakePostgres(), folder = try ScratchFolder(), file = try ScratchFile("-- "), progress = ProgressLog()
        try file.descriptor.seek(offset: 0, from: .end)
        // Only what a dump needs.
        try folder.add(tool: "pg_dump", version: "17.5", script: ToolScript.dump)
        let service = DumpService.test(PostgresSessions(tools: folder.tools), tools: folder.tools, free: 1 << 30)
        let report = try await service.dump(DumpRequest(format: format), of: makeConfig(.postgres, at: server.listener.endpoint), to: file, progress: progress.handler)
        let text = "--format=\(format == .sql ? "plain" : "custom")\n" + FakePostgres.rows.joined()
        #expect(try file.text == "-- " + text)
        #expect(report.objects == 1 && report.items == 2 && report.bytes == Int64(text.utf8.count))
        #expect(progress.all.first?.current == "Connecting" && progress.all.last?.current == "public.users")
        let statements = server.log.statements
        let limit = try #require(statements.firstIndex { $0.hasPrefix("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY") })
        #expect(try #require(statements.firstIndex { $0.hasPrefix("COPY public.users") }) > limit)
        // The tool has no connection of its own with the server.
        #expect(server.listener.totalCount == 1)
        try await waitUntil { server.log.goodbyes == 1 }
    }

    /// Whatever it wrote, it did not come from this server.
    @Test func aDumpOfPostgresThatNobodyServedIsAnError() async throws {
        let server = try await FakePostgres(), folder = try ScratchFolder(), file = try ScratchFile()
        try folder.add(tool: "pg_dump", version: "17.5", script: "echo \"$1\"")
        let service = DumpService.test(PostgresSessions(tools: folder.tools), tools: folder.tools, free: 1 << 30)
        let error = try await failure { try await service.dump(DumpRequest(format: .sql), of: makeConfig(.postgres, at: server.listener.endpoint), to: file) }
        guard case .connection(let reason) = error else { return #expect(Bool(false), "\(error)") }
        #expect(reason.hasPrefix("pg_dump said that it had finished, but it never connected"))
        try await waitUntil { server.log.goodbyes == 1 }
    }

    /// The whole way of an archive, on a Mac that only has `pg_restore`.
    @Test func anArchiveOfPostgresIsRestoredWithoutPgDump() async throws {
        let server = try await FakePostgres(), folder = try ScratchFolder(), file = try ScratchFile(Samples.archive)
        try folder.add(tool: "pg_restore", version: "17.5", script: ToolScript.restore)
        let service = DumpService.test(PostgresSessions(tools: folder.tools), tools: folder.tools)
        #expect(try await service.inspect(file).objects == ["public.users"])
        let report = try await service.restore(file, into: makeConfig(.postgres, at: server.listener.endpoint))
        #expect(report.objects == 1 && report.items == 2)
        #expect(server.log.copied == Data("1\n2\n".utf8))
        let work = server.log.statements.filter { ["BEGIN", "CREATE", "COPY", "COMMIT"].contains($0.prefix { $0 != " " }) }
        #expect(work == ["BEGIN", "CREATE TABLE public.users (id integer);", "COPY public.users (id) FROM stdin;", "COMMIT"])
        #expect(server.listener.totalCount == 1)
        try await waitUntil { server.log.goodbyes == 1 }
    }

    @Test func aDumpOfPostgresThatCannotFitDoesNotStart() async throws {
        let server = try await FakePostgres(tables: [["public", "users", "r", "5", "900000000000", nil]]), folder = try ScratchFolder(), file = try ScratchFile()
        try folder.add(tool: "pg_dump", version: "17.5", script: "echo \"$1\"")
        let service = DumpService.test(PostgresSessions(tools: folder.tools), tools: folder.tools, free: 5_000_000_000)
        let error = try await failure { try await service.dump(DumpRequest(format: .postgresCustom), of: makeConfig(.postgres, at: server.listener.endpoint), to: file) }
        #expect(error == .file("The database takes 900 GB in the server, and the disk has only 5 GB free. Make some space, or choose another disk."))
        #expect(try file.content.isEmpty)
        try await waitUntil { server.log.goodbyes == 1 }
    }

    /// Nobody can know it before connecting (DMP-5).
    @Test func aServerNewerThanTheToolIsExplained() async throws {
        let server = try await FakePostgres(version: "18.1"), folder = try ScratchFolder(), file = try ScratchFile()
        for tool in ["pg_dump", "pg_restore"] { try folder.add(tool: tool, version: "17.5") }
        let service = DumpService.test(PostgresSessions(tools: folder.tools), tools: folder.tools), config = makeConfig(.postgres, at: server.listener.endpoint)
        #expect(await service.availability(of: .postgresCustom, for: config) == .available)
        let error = try await failure { try await service.dump(DumpRequest(format: .postgresCustom), of: config, to: file) }
        #expect(error == .unsupported("This needs pg_dump 18 or later, and the newest one on this Mac is 17.5. To install it, run “brew install postgresql@18” in Terminal."))
        #expect(try file.content.isEmpty)
        try await waitUntil { server.log.goodbyes == 1 }
    }

    // MARK: Interruptions

    @Test func cancellingADumpEndsTheConnection() async throws {
        let server = try await FakeRedis([0: Self.keys]), file = try ScratchFile(), service = service
        server.beSilent(from: "SCAN")
        let dumping = Task { try await service.dump(DumpRequest(format: .redisKeys), of: makeConfig(.redis, at: server.listener.endpoint, database: "0"), to: file) }
        try await waitUntil { server.commands.contains("SCAN") }
        dumping.cancel()
        #expect(try await failure { try await dumping.value } == .cancelled)
        #expect(server.listener.totalCount == 1)
    }

    @Test func aConnectionThatDropsIsNotOpenedAgain() async throws {
        let server = try await FakeRedis([0: Self.keys]), file = try ScratchFile(), service = service
        server.beSilent(from: "SCAN")
        let dumping = Task { try await service.dump(DumpRequest(format: .redisKeys), of: makeConfig(.redis, at: server.listener.endpoint, database: "0"), to: file) }
        try await waitUntil { server.commands.contains("SCAN") }
        server.listener.dropConnections()
        guard case .connection = try await failure({ try await dumping.value }) else { return #expect(Bool(false)) }
        #expect(server.listener.totalCount == 1)
    }

    /// The server repeats what it got, as a badly made proxy could (CON-9).
    @Test func errorsDoNotHaveThePassword() async throws {
        let server = try await FakeRedis(password: "right"), file = try ScratchFile(), service = service
        let config = makeConfig(.redis, at: server.listener.endpoint, database: "0", password: "s3cret-Pass")
        let error = try await failure { try await service.dump(DumpRequest(format: .redisKeys), of: config, to: file) }
        guard case .authentication = error else { return #expect(Bool(false), "\(error)") }
        #expect(!"\(error)".contains("s3cret-Pass"))
    }

    /// What goes to the history and to the activity log says nothing about the server (D7).
    @Test func theRestOfTheAppCanHideTheServer() async throws {
        let config = makeConfig(.redis, at: HostPort(host: "127.0.0.1", port: 1), database: "0"), file = try ScratchFile(), service = service
        let error = try await failure { try await service.dump(DumpRequest(format: .redisKeys), of: config, to: file) }
        #expect(error.localizedDescription.contains("127.0.0.1:1"))
        #expect(!ConnectionMask(config).message(of: error).contains("127.0.0.1"))
    }
}
