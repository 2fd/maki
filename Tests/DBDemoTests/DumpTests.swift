import DBCore
import DBDemo
import DBLanguage
import Foundation
import Synchronization
import System
import Testing

/// Each format with the engines that write it.
private let formats: [(engine: Engine, format: DumpFormat)] = Engine.allCases.flatMap { engine in DumpFormat.supported(by: engine).map { (engine, $0) } }

@Suite("Demo dumps")
struct DumpTests {
    @Test(arguments: formats)
    func aDumpSaysWhatItHasAndIsRestored(engine: Engine, format: DumpFormat) async throws {
        let provider = DemoDumpProvider(), file = try TemporaryFile(), target = config(engine, database: "marketplace")
        #expect(await provider.availability(of: format, for: target) == .available)
        let dumped = try await provider.dump(DumpRequest(format: format), of: target, to: file.descriptor) { _ in }
        #expect(try dumped.bytes == file.size && dumped.bytes > 1_000 && dumped.bytes < 1 << 20)
        #expect(dumped.warnings.isEmpty)
        // pg_dump does not count rows, and neither does a copy of a file.
        #expect((dumped.items == nil) == (engine == .postgres || format == .sqliteDatabase))

        let inspection = try await provider.inspect(try file.copy().descriptor)
        #expect(inspection.format == format && inspection.engine == engine && inspection.database == (engine == .sqlite ? nil : "marketplace"))
        // An SQL file of SQLite does not say it.
        #expect(inspection.source?.hasPrefix(engine.displayName) == (engine == .sqlite && format == .sql ? nil : true))
        #expect(inspection.objects.count == dumped.objects)
        #expect(inspection.objects.isEmpty == (engine == .redis) && (inspection.items != nil) == (engine == .redis))
        #expect(inspection.isDestructive == (format == .sqliteDatabase) && inspection.warnings.isEmpty != (format == .sqliteDatabase))

        let content = try file.content()
        let restored = try await provider.restore(try file.copy().descriptor, into: target, options: RestoreOptions()) { _ in }
        #expect(restored == dumped)
        #expect(try file.content() == content)
    }

    @Test(arguments: formats)
    func dumpsAreTheSameOnEveryRunAndSayNothingOfTheConnection(engine: Engine, format: DumpFormat) async throws {
        let connection = try #require((DemoData.connections + DemoData.services).first { config in
            config.engine == engine && config.dumpFormats.contains(format) && config.hosts.first?.host != "localhost" && (config.password != nil || config.hosts.isEmpty)
        })
        let first = try TemporaryFile(), second = try TemporaryFile()
        for file in [first, second] { _ = try await DemoDumpProvider().dump(DumpRequest(format: format), of: connection, to: file.descriptor) { _ in } }
        let content = try first.content()
        #expect(try content == second.content())
        for secret in [connection.password, connection.hosts.first?.host, connection.placeDetail].compactMap(\.self) {
            #expect(content.range(of: Data(secret.utf8)) == nil)
        }
    }

    @Test func aDumpHasOnlyWhatWasAskedFor() async throws {
        let orders = table("orders"), users = table("users"), summaries = ObjectRef(schema: "public", name: "order_summaries", kind: .view)
        func dump(_ objects: [ObjectRef]?, _ content: DumpContent, format: DumpFormat = .sql, engine: Engine = .postgres) async throws -> (names: [String], report: DumpReport, text: String) {
            let provider = DemoDumpProvider(), file = try TemporaryFile()
            let report = try await provider.dump(DumpRequest(format: format, objects: objects, content: content), of: config(engine), to: file.descriptor) { _ in }
            return (try await provider.inspect(file.descriptor).objects, report, String(decoding: try file.content(), as: UTF8.self))
        }
        let chosen = try await dump([orders, users, orders], .structureAndData)
        // Users go first because orders reference them.
        #expect(chosen.names == ["public.users", "public.orders"])
        #expect(chosen.text.contains("CREATE TABLE \"public\".\"orders\"") && chosen.text.contains("COPY \"public\".\"orders\""))
        #expect(!chosen.text.contains("CREATE TABLE \"public\".\"products\""))

        let structure = try await dump(nil, .structureOnly)
        #expect(structure.text.contains("CREATE TABLE") && !structure.text.contains("COPY "))
        #expect(structure.text.contains("CREATE SCHEMA IF NOT EXISTS \"analytics\";"))
        #expect(structure.names.contains("public.order_summaries"))
        let data = try await dump([orders, summaries], .dataOnly)
        #expect(data.names == ["public.orders"] && !data.text.contains("CREATE "))

        let documents = try await dump([ObjectRef(name: "reviews", kind: .collection)], .structureOnly, format: .mongoArchive, engine: .mongodb)
        #expect(documents.names == ["reviews"] && documents.report.items == 0)
        let mysql = try await dump([table("users", .mysql)], .dataOnly, engine: .mysql)
        let count = try await open(.mysql).count(table("users", .mysql), filter: .none).value
        #expect(mysql.report == DumpReport(objects: 1, items: count, bytes: Int64(mysql.text.utf8.count)))
    }

    @Test func aWrongSelectionWritesNothing() async throws {
        let provider = DemoDumpProvider(), file = try TemporaryFile()
        func error(_ objects: [ObjectRef], _ engine: Engine, content: DumpContent = .structureAndData) async throws -> DBError? {
            let request = DumpRequest(format: DumpFormat.supported(by: engine)[0], objects: objects, content: content)
            return await failure { _ = try await provider.dump(request, of: config(engine), to: file.descriptor) { _ in } }
        }
        #expect(serverCode(try await error([table("users"), table("nope")], .postgres)) == "42P01")
        #expect(serverCode(try await error([ObjectRef(name: "nope", kind: .collection)], .mongodb)) == "NamespaceNotFound")
        #expect(try await error([], .postgres)?.isUnsupported == true)
        #expect(try await error([], .mongodb)?.isUnsupported == true)
        #expect(try await error([ObjectRef(schema: "public", name: "order_summaries", kind: .view)], .postgres, content: .dataOnly)?.isUnsupported == true)
        #expect(try await error([ObjectRef(name: "session:1")], .redis)?.isUnsupported == true)
        #expect(try file.size == 0)
    }

    @Test(arguments: formats)
    func progressGoesFromNothingToEverything(engine: Engine, format: DumpFormat) async throws {
        let provider = DemoDumpProvider(), file = try TemporaryFile(), log = ProgressLog()
        let dumped = try await provider.dump(DumpRequest(format: format), of: config(engine), to: file.descriptor, progress: log.add)
        let dump = log.take()
        _ = try await provider.restore(file.descriptor, into: config(engine), options: RestoreOptions(), progress: log.add)
        for steps in [dump, log.take()] {
            #expect(steps.count > 2)
            #expect(steps.map(\.completedObjects) == steps.map(\.completedObjects).sorted() && steps.map(\.bytes) == steps.map(\.bytes).sorted())
            let first = try #require(steps.first), last = try #require(steps.last)
            #expect(first.completedObjects == 0 && first.bytes == 0)
            #expect(steps.dropLast().allSatisfy { $0.current != nil } && last.current == nil)
            #expect(last.completedObjects == last.totalObjects && last.bytes == dumped.bytes)
            #expect(last.totalObjects == (engine == .redis ? dumped.items : dumped.objects))
            #expect(Set(steps.map(\.totalObjects)).count == 1)
        }
        #expect(dump.allSatisfy { $0.totalBytes == nil })
    }

    @Test func aRestoreGoesOnlyToTheSameEngine() async throws {
        let provider = DemoDumpProvider(), file = try TemporaryFile()
        _ = try await provider.dump(DumpRequest(format: .sql), of: config(.mysql), to: file.descriptor) { _ in }
        let error = await failure { _ = try await provider.restore(file.descriptor, into: config(.postgres), options: RestoreOptions()) { _ in } }
        #expect(error?.isUnsupported == true)
    }

    @Test func aFileThatCannotBeWrittenFails() async throws {
        let readOnly = try FileDescriptor.open("/dev/null", .readOnly)
        defer { try? readOnly.close() }
        let provider = DemoDumpProvider()
        #expect(await failure { _ = try await provider.dump(DumpRequest(format: .sql), of: config(.mysql), to: readOnly) { _ in } }?.isFile == true)
    }
}

@Suite("Demo dump inspections")
struct DumpInspectionTests {
    @Test(arguments: [
        (Data("PGDMP\u{1}\u{10}\0".utf8), DumpFormat.postgresCustom, Engine.postgres), (Data([0x6D, 0xE2, 0x99, 0x81, 0, 0]), .mongoArchive, .mongodb),
        (Data("{\"version\":1}\n".utf8), .redisKeys, .redis), (Data("--\n-- PostgreSQL database dump\n--\n".utf8), .sql, .postgres),
        (Data("-- MySQL dump 10.13\n".utf8), .sql, .mysql), (Data("/*M!999999 */\n-- MariaDB dump 10.19\n".utf8), .sql, .mysql),
    ])
    func filesFromOtherToolsAreRecognized(content: Data, format: DumpFormat, engine: Engine) async throws {
        let inspection = try await DemoDumpProvider().inspect(try TemporaryFile(content).descriptor)
        #expect(inspection == DemoData.inspection(of: format, engine: engine))
        #expect(inspection.format == format && inspection.engine == engine)
        #expect(inspection.source != nil && !inspection.isDestructive && inspection.warnings.isEmpty)
        #expect(inspection.objects.isEmpty != (inspection.items == nil))
    }

    @Test func anSQLFileMayNotSayItsEngine() async throws {
        let provider = DemoDumpProvider(), file = try TemporaryFile(Data("CREATE TABLE a (b int);\n".utf8))
        let inspection = try await provider.inspect(file.descriptor)
        #expect(inspection.format == .sql && inspection.engine == nil && inspection.source == nil && inspection.database == nil)
        #expect(try await provider.restore(file.descriptor, into: config(.mysql), options: RestoreOptions()) { _ in }.bytes == file.size)
        #expect(await failure { _ = try await provider.restore(file.descriptor, into: config(.redis), options: RestoreOptions()) { _ in } }?.isUnsupported == true)
    }

    @Test func otherFilesAreRejected() async throws {
        let provider = DemoDumpProvider()
        for content in [Data(), Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0])] {
            let file = try TemporaryFile(content)
            #expect(await failure { _ = try await provider.inspect(file.descriptor) }?.isFile == true)
            #expect(await failure { _ = try await provider.restore(file.descriptor, into: config(.mysql), options: RestoreOptions()) { _ in } }?.isFile == true)
        }
        let pipe = try FileDescriptor.pipe()
        defer { try? pipe.readEnd.close(); try? pipe.writeEnd.close() }
        #expect(await failure { _ = try await provider.inspect(pipe.readEnd) }?.isFile == true)
    }

    @Test func aHugeFileIsNotReadWhole() async throws {
        let file = try TemporaryFile(Data("PGDMP".utf8))
        try #require(ftruncate(file.descriptor.rawValue, 1 << 40) == 0)
        let log = ProgressLog()
        let report = try await DemoDumpProvider().restore(file.descriptor, into: config(.postgres), options: RestoreOptions(), progress: log.add)
        #expect(report.bytes == 1 << 40 && log.take().last?.bytes == 1 << 40)
    }

    @Test func destructiveAndRefusedFiles() async throws {
        #expect(DemoData.destructiveInspection.isDestructive && !DemoData.destructiveInspection.warnings.isEmpty)
        #expect(!DemoData.refusedInspection.isDestructive && DemoData.refusedInspection.warnings.contains { $0.contains("\\!") })
        let file = try TemporaryFile(), target = config(.postgres), log = ProgressLog()

        let destructive = DemoDumpProvider(behavior: .destructiveFile)
        #expect(try await destructive.inspect(file.descriptor) == DemoData.destructiveInspection)
        let restored = try await destructive.restore(file.descriptor, into: target, options: RestoreOptions(replacesExisting: true)) { _ in }
        #expect(restored.objects == DemoData.destructiveInspection.objects.count)

        let refused = DemoDumpProvider(behavior: .refusedFile)
        #expect(await failure { _ = try await refused.inspect(file.descriptor) }?.isUnsupported == true)
        let error = await failure { _ = try await refused.restore(file.descriptor, into: target, options: RestoreOptions(), progress: log.add) }
        #expect(error?.isUnsupported == true && !log.take().isEmpty)
    }

    /// Screenshots with better warnings than the real ones would hide what the app does not say.
    @Test func theWarningsAreTheOnesOfTheRealInspector() async throws {
        func inspect(_ statements: [Int: String]) async throws -> DumpInspection {
            var lines = Array(repeating: "", count: 1_400)
            for (line, statement) in statements { lines[line - 1] = statement }
            let file = try TemporaryFile(Data((["-- PostgreSQL database dump"] + lines.dropFirst() + ["-- PostgreSQL database dump complete\n"]).joined(separator: "\n").utf8))
            return try await SQLScriptInspector.inspect(DumpReader(file.descriptor)).dump
        }
        // As `pg_dump --clean` does with all that the demo has.
        let dump = try TemporaryFile()
        _ = try await DemoDumpProvider().dump(DumpRequest(format: .sql), of: config(.postgres), to: dump.descriptor) { _ in }
        let text = String(decoding: try DumpReader(dump.descriptor).read(upTo: 1 << 22), as: UTF8.self)
        var drops = "", creations = ""
        for name in DemoData.destructiveInspection.objects {
            let quoted = "\"" + name.replacing(".", with: "\".\"") + "\""
            let kind = try #require(["TABLE", "MATERIALIZED VIEW", "VIEW"].first { text.contains("CREATE \($0) \(quoted)") })
            drops += "DROP \(kind) IF EXISTS \(name); "
            creations += kind == "TABLE" ? "CREATE TABLE \(name) (id bigint); " : "CREATE \(kind) \(name) AS SELECT 1; "
        }
        let destructive = try await inspect([
            18: drops, 40: creations,
            912: "DELETE FROM public.orders WHERE status = 'cancelled';", 1_340: "CREATE INDEX CONCURRENTLY orders_by_day ON public.orders (created_at);",
        ])
        #expect(destructive.warnings == DemoData.destructiveInspection.warnings && destructive.isDestructive)
        #expect(destructive.replacement == DemoData.destructiveInspection.replacement)
        #expect(destructive.canReplace == DemoData.destructiveInspection.canReplace)
        let refused = try await inspect([1_204: "\\! open -a Calculator", 1_205: "\\copy public.orders from 'orders.csv'"])
        #expect(refused.warnings == DemoData.refusedInspection.warnings && !refused.isDestructive)
    }

    @Test(arguments: Engine.allCases.filter { DumpFormat.supported(by: $0).contains(.sql) }, [DumpContent.structureAndData, .structureOnly, .dataOnly])
    func anSQLDumpSaysWhatTheRealInspectorSees(engine: Engine, content: DumpContent) async throws {
        let provider = DemoDumpProvider(), file = try TemporaryFile()
        _ = try await provider.dump(DumpRequest(format: .sql, content: content), of: config(engine), to: file.descriptor) { _ in }
        let demo = try await provider.inspect(file.descriptor), real = try await SQLScriptInspector.inspect(DumpReader(file.descriptor), dialect: SQLDialect(engine: engine)).dump
        #expect(demo.warnings == real.warnings && demo.addsRows == real.addsRows && demo.canReplace == real.canReplace && demo.replacement == real.replacement)
        #expect(demo.addsRows == (content == .dataOnly))
    }

    @Test func anInspectionCanBeAnything() async throws {
        let odd = DumpInspection(format: .mongoArchive, engine: .mongodb)
        let provider = DemoDumpProvider(behavior: DemoDumpBehavior(inspection: odd)), log = ProgressLog()
        let report = try await provider.restore(try TemporaryFile().descriptor, into: config(.mongodb), options: RestoreOptions(), progress: log.add)
        #expect(report == DumpReport(objects: 0, bytes: 0))
        #expect(log.take().allSatisfy { $0.totalObjects == nil && $0.completedObjects == 0 })
    }
}

@Suite("Demo dump behaviour", .timeLimit(.minutes(1)))
struct DumpBehaviorTests {
    private static let dropped = DBError.connection("The connection dropped.")

    @Test func missingPostgresToolsLeaveTheOtherEnginesWorking() async throws {
        let provider = DemoDumpProvider(behavior: .withoutPostgresTools), file = try TemporaryFile()
        for format in DumpFormat.supported(by: .postgres) {
            guard case .unavailable(let reason) = await provider.availability(of: format, for: config(.postgres)) else { Issue.record("available"); return }
            #expect(reason.contains("pg_dump") && reason.contains("brew install"))
            #expect(await failure { _ = try await provider.dump(DumpRequest(format: format), of: config(.postgres), to: file.descriptor) { _ in } } == .unsupported(reason))
        }
        #expect(try file.size == 0)
        #expect(await provider.availability(of: .sql, for: config(.mysql)) == .available)
        provider.behavior = DemoDumpBehavior()
        #expect(await provider.availability(of: .postgresCustom, for: config(.postgres)) == .available)
    }

    @Test(arguments: Engine.allCases)
    func enginesOnlyHaveTheirFormats(engine: Engine) async {
        let provider = DemoDumpProvider()
        for format in DumpFormat.allCases {
            let isAvailable = await provider.availability(of: format, for: config(engine)) == .available
            #expect(isAvailable == DumpFormat.supported(by: engine).contains(format))
        }
    }

    @Test func warningsAreInTheReports() async throws {
        let provider = DemoDumpProvider(behavior: DemoDumpBehavior(warnings: ["The view order_summaries was left out: permission denied."])), file = try TemporaryFile()
        let dumped = try await provider.dump(DumpRequest(format: .sql), of: config(.mysql), to: file.descriptor) { _ in }
        let restored = try await provider.restore(file.descriptor, into: config(.mysql), options: RestoreOptions()) { _ in }
        #expect(dumped.warnings == provider.behavior.warnings && restored.warnings == provider.behavior.warnings)
    }

    @Test func aFailureComesAtHalfOfTheWork() async throws {
        let failures = Dictionary(uniqueKeysWithValues: DemoDumpOperation.allCases.map { ($0, Self.dropped) })
        let provider = DemoDumpProvider(behavior: DemoDumpBehavior(failures: failures)), log = ProgressLog()
        let file = try TemporaryFile(), target = config(.postgres), request = DumpRequest(format: .sql)
        #expect(await failure { _ = try await provider.dump(request, of: target, to: file.descriptor, progress: log.add) } == Self.dropped)
        let last = try #require(log.take().last)
        #expect(last.completedObjects > 0 && last.completedObjects < last.totalObjects ?? 0)
        #expect(try last.bytes == file.size && last.bytes > 0)
        #expect(await failure { _ = try await provider.inspect(file.descriptor) } == Self.dropped)
        #expect(await failure { _ = try await provider.restore(file.descriptor, into: target, options: RestoreOptions(), progress: log.add) } == Self.dropped)
        #expect(log.take().last?.current != nil)

        provider.behavior.failures = [:]
        #expect(try await provider.inspect(file.descriptor).engine == .postgres)
    }

    @Test func eachStepWaits() async throws {
        let provider = DemoDumpProvider(behavior: DemoDumpBehavior(stepDelay: .milliseconds(10))), file = try TemporaryFile(), log = ProgressLog()
        let time = try await ContinuousClock().measure {
            _ = try await provider.dump(DumpRequest(format: .mongoArchive), of: config(.mongodb), to: file.descriptor, progress: log.add)
        }
        #expect(time >= .milliseconds(10) * (log.take().count - 1))
        #expect(try await ContinuousClock().measure { _ = try await provider.inspect(file.descriptor) } >= .milliseconds(10))
    }

    @Test(arguments: [DemoDumpBehavior(stopsHalfway: true), DemoDumpBehavior(stepDelay: .seconds(3_600))])
    func cancellingStopsADumpAndARestore(behavior: DemoDumpBehavior) async throws {
        let provider = DemoDumpProvider(behavior: behavior), target = config(.mysql)
        let isHalfway = behavior.stopsHalfway
        let source = try TemporaryFile(Data("-- MySQL dump 10.13\n".utf8)), output = try TemporaryFile()
        let works: [@Sendable (@escaping DumpProgressHandler) async throws -> DumpReport] = [
            { try await provider.dump(DumpRequest(format: .sql), of: target, to: output.descriptor, progress: $0) },
            { try await provider.restore(source.descriptor, into: target, options: RestoreOptions(), progress: $0) },
        ]
        for work in works {
            let (steps, reports) = AsyncStream.makeStream(of: DumpProgress.self)
            let task = Task { try await work { reports.yield($0) } }
            for await step in steps where !isHalfway || step.completedObjects == (step.totalObjects ?? 0) / 2 { break }
            task.cancel()
            #expect(await failure { _ = try await task.value } == .cancelled)
        }
        let inspection = Task { try await provider.inspect(source.descriptor) }
        inspection.cancel()
        #expect(await failure { _ = try await inspection.value } == .cancelled)
    }
}

// MARK: Support

/// A file without a name. It stays open until the process ends: closing it on `deinit` could come before the last use of the descriptor.
private struct TemporaryFile: Sendable {
    let descriptor: FileDescriptor

    init(_ content: Data = Data()) throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let path = FilePath(folder).appending("demo-dump-\(UUID().uuidString)")
        descriptor = try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        unlink(path.string)
        try descriptor.writeAll(content)
    }

    var size: Int64 { get throws { try DumpReader(descriptor).size } }
    func content() throws -> Data { try DumpReader(descriptor).read(exactly: Int(size)) }
    func copy() throws -> TemporaryFile { try TemporaryFile(content()) }
}

private final class ProgressLog: Sendable {
    private let steps = Mutex<[DumpProgress]>([])

    var add: DumpProgressHandler { { step in self.steps.withLock { $0.append(step) } } }

    /// What was reported since the last call.
    func take() -> [DumpProgress] {
        steps.withLock { steps in
            defer { steps = [] }
            return steps
        }
    }
}

private extension DBError {
    var isFile: Bool { if case .file = self { true } else { false } }
}
