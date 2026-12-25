import DBCore
import Foundation
import Synchronization

/// A session that ends only when the server stopped what was running. The drivers ask for that over another connection, and a server
/// that is working does not notice that its client left: without waiting, a statement that the user stopped could go on and be saved.
final class TrackedSession<Base: DatabaseSession>: DatabaseSession {
    private struct State {
        /// How to cancel each call that did not return.
        var calls: [Int: @Sendable () -> Void] = [:]
        var lastCall = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
        var closing: Task<Void, Never>?
    }

    private let base: Base
    private let patience: Duration
    private let onClose: @Sendable () -> Void
    private let state = Mutex(State())

    init(_ base: Base, patience: Duration, onClose: @escaping @Sendable () -> Void) {
        self.base = base
        self.patience = patience
        self.onClose = onClose
    }

    deinit { onClose() }

    // MARK: End

    /// Everybody who calls it waits for the same end.
    func close() async {
        let closing = state.withLock { state in
            let closing = state.closing ?? Task { await stopAndClose() }
            state.closing = closing
            return closing
        }
        await closing.value
    }

    private func stopAndClose() async {
        let calls = state.withLock { Array($0.calls.values) }
        if !calls.isEmpty {
            for cancel in calls { cancel() }
            await wait(atMost: patience) { [self] in await idle() }
        }
        await base.close()
        onClose()
    }

    private func idle() async {
        await withCheckedContinuation { continuation in
            let isIdle = state.withLock { state in
                if !state.calls.isEmpty { state.waiting.append(continuation) }
                return state.calls.isEmpty
            }
            if isIdle { continuation.resume() }
        }
    }

    /// In a task of its own, because one that is cancelled before the driver sees it still counts, and `cancel()` would come too early.
    private func run<Value: Sendable>(_ body: @escaping @Sendable (Base) async throws -> Value) async throws -> Value {
        let (id, call) = try state.withLock { state in
            guard state.closing == nil else { throw DBError.cancelled }
            let call = Task { [base] in try await body(base) }
            state.lastCall += 1
            state.calls[state.lastCall] = { call.cancel() }
            return (state.lastCall, call)
        }
        defer { ended(id) }
        return try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
    }

    private func ended(_ id: Int) {
        let waiting = state.withLock { state in
            state.calls[id] = nil
            guard state.calls.isEmpty else { return [CheckedContinuation<Void, Never>]() }
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }

    // MARK: Everything else

    var engine: Engine { base.engine }
    var purpose: SessionPurpose { base.purpose }
    var serverInfo: ServerInfo { get async { await base.serverInfo } }
    // The protocol has an answer of its own for these three, so nothing else would notice that they are missing here.
    var readOnlyGuarantee: ReadOnlyGuarantee { get async { await base.readOnlyGuarantee } }
    var chargesForReading: Bool { get async { await base.chargesForReading } }
    func userAccess() async throws -> UserAccess? { try await run { try await $0.userAccess() } }
    var currentDatabase: String? { get async { await base.currentDatabase } }
    var isAlive: Bool { get async { await base.isAlive } }

    func cancel() async { await base.cancel() }
    func ping() async throws { try await run { try await $0.ping() } }
    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] { try await run { try await $0.execute(text, options: options) } }
    func listDatabases() async throws -> [String] { try await run { try await $0.listDatabases() } }
    func useDatabase(_ name: String) async throws { try await run { try await $0.useDatabase(name) } }
    func listSchemas() async throws -> [String] { try await run { try await $0.listSchemas() } }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { try await run { try await $0.listObjects(schema: schema) } }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await run { try await $0.describe(object) } }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { try await run { try await $0.browse(request) } }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { try await run { try await $0.count(object, filter: filter) } }
    func preview(_ changes: ChangeSet) async throws -> [String] { try await run { try await $0.preview(changes) } }
    func apply(_ changes: ChangeSet) async throws { try await run { try await $0.apply(changes) } }
}

extension TrackedSession: KeyValueSession where Base: KeyValueSession {
    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage {
        try await run { try await $0.scanKeys(pattern: pattern, cursor: cursor, limit: limit) }
    }
    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? { try await run { try await $0.readKey(key, limit: limit) } }
    func mutate(_ mutation: KeyMutation) async throws { try await run { try await $0.mutate(mutation) } }
}

extension TrackedSession: QueryEstimating where Base: QueryEstimating {
    func estimate(_ text: String) async throws -> QueryEstimate { try await run { try await $0.estimate(text) } }
}

extension TrackedSession: DumpingSession where Base: DumpingSession {
    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await run { try await $0.dump(request, to: output, progress: progress) }
    }
    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await run { try await $0.restore(inspection, from: input, options: options, progress: progress) }
    }
}
