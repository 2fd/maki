import DBCore
import Foundation
import Synchronization

/// Sessions that only dump, as the test says, and remember how they were used.
final class StubSessions: SessionProviding {
    enum Work: Sendable {
        case dump(DumpRequest, DumpWriter, DumpProgressHandler)
        case restore(DumpInspection, DumpReader, RestoreOptions, DumpProgressHandler)
    }

    struct Log: Sendable {
        var configs: [ConnectionConfig] = []
        var purposes: [SessionPurpose] = []
        var works = 0, closes = 0, sizes = 0
    }

    fileprivate let state = Mutex(Log())
    var log: Log { state.withLock { $0 } }

    private let opening: @Sendable () async throws -> Void
    fileprivate let work: @Sendable (Work) async throws -> DumpReport
    fileprivate let objects: @Sendable () async throws -> [ObjectInfo]
    /// What the server answers to a statement.
    fileprivate let answer: @Sendable (String) async throws -> [ResultSet]
    private let canDump: Bool

    init(canDump: Bool = true, _ work: @escaping @Sendable (Work) async throws -> DumpReport = { _ in DumpReport(objects: 1, bytes: 0) },
         objects: @escaping @Sendable () async throws -> [ObjectInfo] = { [] }, answer: @escaping @Sendable (String) async throws -> [ResultSet] = { _ in [] },
         opening: @escaping @Sendable () async throws -> Void = {}) {
        self.canDump = canDump
        self.objects = objects
        self.answer = answer
        self.opening = opening
        self.work = work
    }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        state.withLock { $0.configs.append(config); $0.purposes.append(purpose) }
        try await opening()
        return canDump ? StubDumper(self, config, purpose) : StubSession(self, config, purpose)
    }
}

private class StubSession: DatabaseSession, @unchecked Sendable {
    let engine: Engine, purpose: SessionPurpose
    let owner: StubSessions

    init(_ owner: StubSessions, _ config: ConnectionConfig, _ purpose: SessionPurpose) {
        self.owner = owner
        self.purpose = purpose
        engine = config.engine
    }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        owner.state.withLock { $0.sizes += 1 }
        return try await owner.objects()
    }
    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] { try await owner.answer(text) }
    func close() async { owner.state.withLock { $0.closes += 1 } }

    var serverInfo: ServerInfo { ServerInfo(product: engine.displayName, version: "1") }
    var currentDatabase: String? { "shop" }
    var isAlive: Bool { true }
    func cancel() async {}
    func ping() async throws {}
    func listDatabases() async throws -> [String] { [] }
    func useDatabase(_ name: String) async throws {}
    func listSchemas() async throws -> [String] { [] }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw DBError.cancelled }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { throw DBError.cancelled }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw DBError.cancelled }
    func preview(_ changes: ChangeSet) async throws -> [String] { [] }
    func apply(_ changes: ChangeSet) async throws {}
}

private final class StubDumper: StubSession, DumpingSession, @unchecked Sendable {
    private func run(_ work: StubSessions.Work) async throws -> DumpReport {
        owner.state.withLock { $0.works += 1 }
        return try await owner.work(work)
    }

    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await run(.dump(request, output, progress))
    }
    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await run(.restore(inspection, input, options, progress))
    }
}
