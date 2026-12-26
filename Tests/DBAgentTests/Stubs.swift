import DBCore
import Foundation
import Synchronization
import System
@testable import DBAgent

/// The user's connections. Tests change them while a request waits.
final class StubDirectory: ConnectionDirectory {
    private let state: Mutex<Result<[ConnectionConfig], DBError>>
    init(_ connections: [ConnectionConfig]) { state = Mutex(.success(connections)) }

    func allConnections() async throws -> [ConnectionConfig] { try state.withLock { $0 }.get() }
    func set(_ connections: Result<[ConnectionConfig], DBError>) { state.withLock { $0 = connections } }
    func change(_ alias: String, _ body: (inout ConnectionConfig) -> Void) {
        state.withLock { state in
            guard case .success(var all) = state, let index = all.firstIndex(where: { $0.alias == alias }) else { return }
            body(&all[index])
            state = .success(all)
        }
    }
}

final class StubPolicies: AgentPolicyProviding {
    private let policy: Mutex<AgentPolicy>
    init(_ policy: AgentPolicy) { self.policy = Mutex(policy) }
    func currentPolicy() async -> AgentPolicy { policy.withLock { $0 } }
    func change(_ body: (inout AgentPolicy) -> Void) { policy.withLock { body(&$0) } }
    let alarms = Mutex<[AgentAlarm]>([])
    func pause(because alarm: AgentAlarm) async {
        alarms.withLock { $0.append(alarm) }
        change { $0.isPaused = true }
    }
}

/// Stands for a window with a question. The test answers it, or it closes when its task is cancelled.
final class StubPrompt<Question: Sendable, Answer: Sendable>: Sendable {
    private struct State {
        var questions: [Question] = []
        var open: [Int: CheckedContinuation<Answer, Never>] = [:]
        var mostOpen = 0
        var cancelled = 0
    }
    private let state = Mutex(State())
    private let automatic: Mutex<(@Sendable (Question) async -> Answer)?>
    private let whenCancelled: Answer
    init(whenCancelled: Answer) { self.whenCancelled = whenCancelled; automatic = Mutex(nil) }

    /// Answers without waiting for the test.
    func answer(with body: @escaping @Sendable (Question) async -> Answer) { automatic.withLock { $0 = body } }

    var questions: [Question] { state.withLock { $0.questions } }
    var openCount: Int { state.withLock { $0.open.count } }
    var mostOpen: Int { state.withLock { $0.mostOpen } }
    var cancelledCount: Int { state.withLock { $0.cancelled } }

    func ask(_ question: Question) async -> Answer {
        let number = state.withLock { state in
            state.questions.append(question)
            return state.questions.count - 1
        }
        if let body = automatic.withLock({ $0 }) { return await body(question) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock { state in
                    state.open[number] = continuation
                    state.mostOpen = max(state.mostOpen, state.open.count)
                }
                if Task.isCancelled { cancel(number) }
            }
        } onCancel: { cancel(number) }
    }

    /// Waits until question `number` is on screen.
    func question(_ number: Int = 0) async throws -> Question {
        try await eventually("question \(number) is shown") { self.state.withLock { $0.open[number] != nil } }
        return questions[number]
    }

    func answer(_ number: Int = 0, _ answer: Answer) { state.withLock { $0.open.removeValue(forKey: number) }?.resume(returning: answer) }

    private func cancel(_ number: Int) {
        let continuation = state.withLock { state in
            let continuation = state.open.removeValue(forKey: number)
            if continuation != nil { state.cancelled += 1 }
            return continuation
        }
        continuation?.resume(returning: whenCancelled)
    }
}

final class StubAuthority: ApprovalAuthority {
    let window = StubPrompt<ApprovalRequest, ApprovalDecision>(whenCancelled: .denied(.requesterDisconnected))
    let allowed = Mutex<[UUID]>([])
    func requestApproval(for request: ApprovalRequest) async -> ApprovalDecision { await window.ask(request) }
    func willRunWithoutAsking(_ request: ApprovalRequest) async { allowed.withLock { $0.append(request.id) } }

    func approveAll() { window.answer { .approved(digest: $0.digest) } }
    func approve(_ number: Int = 0) async throws { window.answer(number, .approved(digest: try await window.question(number).digest)) }
}

final class StubLock: AppLockGate {
    let window = StubPrompt<PeerIdentity, DenialReason?>(whenCancelled: .requesterDisconnected)
    private let locked: Mutex<Bool>
    init(isLocked: Bool) { locked = Mutex(isLocked) }

    func set(isLocked: Bool) { locked.withLock { $0 = isLocked } }
    func isLocked() async -> Bool { locked.withLock { $0 } }
    func requestUnlock(for peer: PeerIdentity, expiresAt: Date) async -> DenialReason? {
        guard await isLocked() else { return nil }
        let reason = await window.ask(peer)
        if reason == nil { set(isLocked: false) }
        return reason
    }
}

final class StubAudit: AuditSink {
    private let state = Mutex<[AuditRecord]>([])
    var records: [AuditRecord] { state.withLock { $0 } }
    /// The outcomes in the order in which they arrived, also of the records that another one replaced.
    let arrived = Mutex<[AuditOutcome]>([])
    func record(_ record: AuditRecord) async {
        arrived.withLock { $0.append(record.outcome) }
        state.withLock { records in
            records.removeAll { $0.id == record.id }
            records.append(record)
        }
    }
}

struct OpenedSession: Sendable {
    var config: ConnectionConfig
    var purpose: SessionPurpose
    var session: StubSession
}

final class StubSessions: SessionProviding {
    /// What the server does with a statement. The default answers one row.
    typealias Execute = @Sendable (String, ExecuteOptions) async throws -> [ResultSet]

    private struct State {
        var opened: [OpenedSession] = []
        var onOpen: @Sendable () async throws -> Void = {}
        var onMark: @Sendable (ConnectionConfig) throws -> ConnectionConfig = { $0 }
        var onExecute: Execute = { _, _ in [ResultSet(columns: [ResultColumn(name: "n", typeName: "int8", kind: .integer)], rows: [[.int(1)]], commandTag: "SELECT 1")] }
        var onList: @Sendable () async throws -> [ObjectInfo] = { [] }
        var structure: ObjectStructure?
        var databases: [String] = []
        var guarantee = ReadOnlyGuarantee.unchecked
        /// Only for BigQuery. `nil` gives sessions that cannot estimate.
        var onEstimate: Estimate? = { _ in QueryEstimate(scan: .atMost(3 << 20), billingProject: "acme", region: "EU", kind: .read, statementType: "SELECT") }
    }
    typealias Estimate = @Sendable (String) async throws -> QueryEstimate
    private let state = Mutex(State())

    var opened: [OpenedSession] { state.withLock { $0.opened } }
    func onMark(_ body: @escaping @Sendable (ConnectionConfig) throws -> ConnectionConfig) { state.withLock { $0.onMark = body } }
    func marked(_ config: ConnectionConfig) async throws -> ConnectionConfig { try state.withLock { $0.onMark }(config) }
    func onOpen(_ body: @escaping @Sendable () async throws -> Void) { state.withLock { $0.onOpen = body } }
    func onExecute(_ body: @escaping Execute) { state.withLock { $0.onExecute = body } }
    func onList(_ body: @escaping @Sendable () async throws -> [ObjectInfo]) { state.withLock { $0.onList = body } }
    func set(structure: ObjectStructure) { state.withLock { $0.structure = structure } }
    func set(databases: [String]) { state.withLock { $0.databases = databases } }
    func set(guarantee: ReadOnlyGuarantee) { state.withLock { $0.guarantee = guarantee } }
    func onEstimate(_ body: Estimate?) { state.withLock { $0.onEstimate = body } }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        let (session, canEstimate) = state.withLock { state in
            let session = StubSession(engine: config.engine, purpose: purpose, database: config.database, execute: state.onExecute, estimate: state.onEstimate,
                                      list: state.onList, structure: state.structure, databases: state.databases, guarantee: state.guarantee)
            state.opened.append(OpenedSession(config: config, purpose: purpose, session: session))
            return (session, state.onEstimate != nil)
        }
        try await state.withLock { $0.onOpen }()
        return canEstimate ? session : PlainSession(session)
    }
}

/// Without anything that the other session can do besides being one, as a wrapper that forgets something.
final class PlainSession: DatabaseSession {
    private let base: StubSession
    init(_ base: StubSession) { self.base = base }

    var engine: Engine { base.engine }
    var purpose: SessionPurpose { base.purpose }
    var serverInfo: ServerInfo { get async { await base.serverInfo } }
    var currentDatabase: String? { get async { await base.currentDatabase } }
    var isAlive: Bool { get async { await base.isAlive } }
    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] { try await base.execute(text, options: options) }
    func cancel() async {}
    func ping() async throws {}
    func close() async { await base.close() }
    func listDatabases() async throws -> [String] { [] }
    func useDatabase(_ name: String) async throws {}
    func listSchemas() async throws -> [String] { [] }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await base.describe(object) }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { try await base.browse(request) }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { try await base.count(object, filter: filter) }
    func preview(_ changes: ChangeSet) async throws -> [String] { [] }
    func apply(_ changes: ChangeSet) async throws {}
}

actor StubSession: QueryEstimating {
    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose
    private let body: StubSessions.Execute
    private let list: @Sendable () async throws -> [ObjectInfo]
    private let structure: ObjectStructure?
    private let databases: [String]
    private let estimating: StubSessions.Estimate?
    let readOnlyGuarantee: ReadOnlyGuarantee
    private(set) var estimated: [String] = []
    private(set) var executed: [(text: String, options: ExecuteOptions)] = []
    private(set) var described: [ObjectRef] = []
    private(set) var currentDatabase: String?
    private(set) var closeCount = 0

    init(engine: Engine, purpose: SessionPurpose, database: String?, execute: @escaping StubSessions.Execute, estimate: StubSessions.Estimate? = nil,
         list: @escaping @Sendable () async throws -> [ObjectInfo], structure: ObjectStructure?, databases: [String], guarantee: ReadOnlyGuarantee = .unchecked) {
        estimating = estimate
        readOnlyGuarantee = guarantee
        self.engine = engine
        self.purpose = purpose
        currentDatabase = database
        body = execute
        self.list = list
        self.structure = structure
        self.databases = databases
    }

    var serverInfo: ServerInfo { ServerInfo(product: "Stub", version: "1") }
    var isAlive: Bool { closeCount == 0 }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        executed.append((text, options))
        return try await body(text, options)
    }
    func estimate(_ text: String) async throws -> QueryEstimate {
        estimated.append(text)
        guard let estimating else { throw DBError.unsupported("Not in the stub.") }
        return try await estimating(text)
    }
    func cancel() async {}
    func ping() async throws {}
    func close() async { closeCount += 1 }
    func listDatabases() async throws -> [String] { databases }
    func useDatabase(_ name: String) async throws { currentDatabase = name }
    func listSchemas() async throws -> [String] { [] }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { try await list() }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        described.append(object)
        guard let structure else { throw DBError.unsupported("“\(object.qualifiedName)” does not exist.") }
        return structure
    }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { throw DBError.unsupported("Not in the stub.") }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw DBError.unsupported("Not in the stub.") }
    func preview(_ changes: ChangeSet) async throws -> [String] { throw DBError.unsupported("Not in the stub.") }
    func apply(_ changes: ChangeSet) async throws { throw DBError.unsupported("Not in the stub.") }
}

/// Dumps and restores without a server. The test decides what each one does.
final class StubDumps: DumpProviding {
    typealias Dump = @Sendable (DumpRequest, FileDescriptor, DumpProgressHandler) async throws -> DumpReport
    typealias Restore = @Sendable (Data, RestoreOptions, DumpProgressHandler) async throws -> DumpReport
    enum Started: Sendable, Equatable { case dump(DumpRequest), restore(Data, RestoreOptions) }

    private struct State {
        var availability = DumpAvailability.available
        var restoreAvailability = DumpAvailability.available
        var asked: [(format: DumpFormat, config: ConnectionConfig)] = []
        var askedToRestore: [ConnectionConfig] = []
        var inspected: [Data] = []
        var started: [Started] = []
        var configs: [ConnectionConfig] = []
        var ended = 0
        var onInspect: @Sendable (Data) async throws -> DumpInspection = { _ in DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", database: "old", objects: ["public.users"]) }
        var onDump: Dump = { _, file, _ in
            try file.writeAll(Data("a dump".utf8))
            return DumpReport(objects: 2, items: 30, bytes: 6)
        }
        var onRestore: Restore = { data, _, _ in DumpReport(objects: 1, items: 5, bytes: Int64(data.count)) }
    }
    private let state = Mutex(State())

    var asked: [(format: DumpFormat, config: ConnectionConfig)] { state.withLock { $0.asked } }
    var askedToRestore: [ConnectionConfig] { state.withLock { $0.askedToRestore } }
    var inspected: [Data] { state.withLock { $0.inspected } }
    var started: [Started] { state.withLock { $0.started } }
    var configs: [ConnectionConfig] { state.withLock { $0.configs } }
    /// How many dumps and restores returned, in any way.
    var ended: Int { state.withLock { $0.ended } }
    func set(availability: DumpAvailability) { state.withLock { $0.availability = availability } }
    func set(restoreAvailability: DumpAvailability) { state.withLock { $0.restoreAvailability = restoreAvailability } }
    func onInspect(_ body: @escaping @Sendable (Data) async throws -> DumpInspection) { state.withLock { $0.onInspect = body } }
    func onDump(_ body: @escaping Dump) { state.withLock { $0.onDump = body } }
    func onRestore(_ body: @escaping Restore) { state.withLock { $0.onRestore = body } }

    func availability(of format: DumpFormat, for config: ConnectionConfig) async -> DumpAvailability {
        state.withLock { state in
            state.asked.append((format, config))
            return state.availability
        }
    }

    func availability(restoring file: FileDescriptor, for config: ConnectionConfig) async -> DumpAvailability {
        state.withLock { state in
            state.askedToRestore.append(config)
            return state.restoreAvailability
        }
    }

    func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: FileDescriptor, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        defer { state.withLock { $0.ended += 1 } }
        let body = state.withLock { state in
            state.started.append(.dump(request))
            state.configs.append(config)
            return state.onDump
        }
        return try await body(request, file, progress)
    }

    func inspect(_ file: FileDescriptor) async throws -> DumpInspection {
        let data = try Self.contents(of: file)
        let body = state.withLock { state in
            state.inspected.append(data)
            return state.onInspect
        }
        return try await body(data)
    }

    func restore(_ file: FileDescriptor, into config: ConnectionConfig, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        defer { state.withLock { $0.ended += 1 } }
        let data = try Self.contents(of: file)
        let body = state.withLock { state in
            state.started.append(.restore(data, options))
            state.configs.append(config)
            return state.onRestore
        }
        return try await body(data, options, progress)
    }

    /// From the current position, as `pg_restore` reads its standard input.
    private static func contents(of file: FileDescriptor) throws -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try file.read(into: $0) }
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[..<count])
        }
    }
}
