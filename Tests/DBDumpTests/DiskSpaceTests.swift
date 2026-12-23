import DBCore
import Foundation
import System
import Testing
@testable import DBDump

/// A dump that cannot fit in the disk does not start. One that could fit always does.
@Suite(.timeLimit(.minutes(1))) struct DiskSpaceTests {
    private static let gigabyte: Int64 = 1_000_000_000

    private static func table(_ name: String, _ size: Int64?, schema: String? = nil) -> ObjectInfo {
        ObjectInfo(ref: ObjectRef(schema: schema, name: name), sizeBytes: size.map { Int($0) })
    }

    private static func statistics(_ value: DBValue, named name: String = "dataSize") -> [ResultSet] {
        [ResultSet(columns: ["db", name].map { ResultColumn(name: $0, typeName: "", kind: .text) }, rows: [[.text("shop"), value]])]
    }

    private func dump(_ sessions: StubSessions, _ engine: Engine, _ request: DumpRequest, free: Int64?) async throws -> DumpReport {
        try await DumpService.test(sessions, free: free).dump(request, of: makeConfig(engine), to: try ScratchFile())
    }

    @Test(arguments: [
        (Engine.postgres, DumpFormat.postgresCustom, 25, true), (.postgres, .postgresCustom, 40, false), (.postgres, .sql, 50, true), (.postgres, .sql, 80, false),
        (.mysql, .sql, 50, true), (.mysql, .sql, 80, false), (.mongodb, .mongoArchive, 800, true), (.mongodb, .mongoArchive, 950, false), (.redis, .redisKeys, 0, false),
    ]) func refusesWhatCannotFit(engine: Engine, format: DumpFormat, freeGigabytes: Int64, isRefused: Bool) async throws {
        // A terabyte.
        let sessions = StubSessions(objects: { [Self.table("a", 400 * Self.gigabyte), Self.table("b", 600 * Self.gigabyte), Self.table("view", nil)] },
                                    answer: { #expect($0 == #"{"dbStats": 1}"#); return Self.statistics(.double(1000e9)) })
        let work = { try await dump(sessions, engine, DumpRequest(format: format), free: freeGigabytes * Self.gigabyte) }
        guard isRefused else {
            _ = try await work()
            return #expect(sessions.log.works == 1)
        }
        #expect(try await failure(work)
            == .file("The database takes 1 TB in the server, and the disk has only \(freeGigabytes) GB free. Make some space, or choose another disk."))
        #expect(sessions.log.works == 0 && sessions.log.closes == 1)
    }

    @Test func countsOnlyWhatWasChosen() async throws {
        let sessions = StubSessions(objects: {
            [Self.table("a", 90 * Self.gigabyte, schema: "public"), Self.table("a", 900 * Self.gigabyte, schema: "old"), Self.table("b", 900 * Self.gigabyte, schema: "public")]
        })
        _ = try await dump(sessions, .postgres, DumpRequest(format: .sql, objects: [ObjectRef(schema: "public", name: "a")]), free: 10 * Self.gigabyte)
        let error = try await failure { try await dump(sessions, .postgres, DumpRequest(format: .sql, objects: [ObjectRef(name: "a")]), free: 10 * Self.gigabyte) }
        #expect(error.localizedDescription.hasPrefix("What you chose takes 990 GB"))
        // MySQL names the database of a table sometimes, and MongoDB only knows the size of all of it.
        _ = try await failure { try await dump(sessions, .mysql, DumpRequest(format: .sql, objects: [ObjectRef(name: "b")]), free: Self.gigabyte) }
        let mongo = StubSessions(answer: { _ in Self.statistics(.int(.max)) })
        _ = try await dump(mongo, .mongodb, DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "a")]), free: 0)
    }

    @Test func theStructureAloneAlwaysFits() async throws {
        let sessions = StubSessions(objects: { [Self.table("a", .max)] })
        _ = try await dump(sessions, .mysql, DumpRequest(format: .sql, content: .structureOnly), free: 0)
        #expect(sessions.log.sizes == 0)
    }

    /// The estimate is a help, never a condition.
    @Test func withoutAnEstimateItStarts() async throws {
        let failing = StubSessions(objects: { throw DBError.server(ServerError(message: "denied")) })
        let slow = StubSessions(objects: { try await Task.sleep(for: .seconds(60)); return [] })
        for sessions in [failing, slow, StubSessions(objects: { [Self.table("a", nil)] }), StubSessions()] {
            _ = try await dump(sessions, .mysql, DumpRequest(format: .sql), free: 0)
            #expect(sessions.log.works == 1)
        }
        for answer in [[], Self.statistics(.text("many")), Self.statistics(.int(.max), named: "size"), Self.statistics(.double(.infinity)), Self.statistics(.double(.nan)), [ResultSet(columns: [], rows: [[]])]] {
            _ = try await dump(StubSessions(answer: { _ in answer }), .mongodb, DumpRequest(format: .mongoArchive), free: 0)
        }
        _ = try await dump(StubSessions(objects: { [Self.table("a", .max)] }), .mysql, DumpRequest(format: .sql), free: nil)
    }

    /// The numbers are of the server.
    @Test func hostileSizes() async throws {
        let huge = StubSessions(objects: { [Self.table("a", .max), Self.table("b", .max)] })
        guard case .file = try await failure({ try await dump(huge, .mysql, DumpRequest(format: .sql), free: Self.gigabyte) }) else { return #expect(Bool(false)) }
        let negative = StubSessions(objects: { [Self.table("a", .min), Self.table("b", -1)] })
        _ = try await dump(negative, .mysql, DumpRequest(format: .sql), free: 0)
        _ = try await dump(StubSessions(answer: { _ in Self.statistics(.int(.min)) }), .mongodb, DumpRequest(format: .mongoArchive), free: 0)
    }

    @Test func cancellingWhileTheServerThinks() async throws {
        let sessions = StubSessions(objects: { try await Task.sleep(for: .seconds(60)); return [] })
        let service = DumpService(sessions: sessions, tools: .init(), space: DiskSpace(available: { _ in 0 }, patience: .seconds(60)))
        let dumping = Task { try await service.dump(DumpRequest(format: .sql), of: makeConfig(.mysql), to: try ScratchFile()) }
        try await waitUntil { sessions.log.sizes == 1 }
        dumping.cancel()
        #expect(try await failure { try await dumping.value } == .cancelled)
        #expect(sessions.log.works == 0 && sessions.log.closes == 1)
    }

    @Test func knowsTheDiskOfAFile() throws {
        let file = try ScratchFile(), space = DiskSpace()
        #expect(try #require(space.available(file.descriptor)) > 0)
        #expect(space.available(FileDescriptor(rawValue: 9_999)) == nil)
    }
}
