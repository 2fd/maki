import AppKit
import DBCore
import DBStore
import Foundation
import Synchronization
import System
@testable import DBWorkspaceUI

/// Dumps and restores without a server. The test decides what the files say, what waits and what fails.
final class FakeDumps: DumpProviding {
    enum Call: Hashable, Sendable { case availability, dump, inspect, restore }

    struct Dumped: Sendable {
        let request: DumpRequest
        let config: ConnectionConfig
    }

    struct Restored: Sendable {
        let contents: String
        let options: RestoreOptions
        let config: ConnectionConfig
    }

    struct State: Sendable {
        var unavailable: [DumpFormat: String] = [:]
        /// What is unavailable is only for dumps.
        var canRestore = false
        /// What a dump writes.
        var contents = "-- PostgreSQL database dump\n"
        var progress: [DumpProgress] = []
        var report = DumpReport(objects: 3, items: 341, bytes: 28)
        var inspection = DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", database: "shop", objects: ["public.orders", "public.users"])
        var failures: [Call: DBError] = [:]
        /// The next call waits there after it told its progress. Without `ignoresCancellation`, cancelling its task ends the wait.
        var gates: [Call: Gate] = [:]
        /// As a server that ends its work at the same moment as the user stops it.
        var ignoresCancellation = false
        var checked: [DumpFormat] = []
        var dumped: [Dumped] = []
        var restored: [Restored] = []
        var cancelled: [Call] = []
    }

    let state = Mutex(State())

    func hold(_ call: Call) -> Gate {
        let gate = Gate()
        state.withLock { $0.gates[call] = gate }
        return gate
    }

    func set<Value: Sendable>(_ path: WritableKeyPath<State, Value> & Sendable, _ value: Value) { state.withLock { $0[keyPath: path] = value } }

    var dumped: [Dumped] { state.withLock(\.dumped) }
    var restored: [Restored] { state.withLock(\.restored) }
    var cancelled: [Call] { state.withLock(\.cancelled) }

    // MARK: DumpProviding

    func availability(of format: DumpFormat, for config: ConnectionConfig) async -> DumpAvailability {
        state.withLock { $0.checked.append(format) }
        try? await enter(.availability)
        return state.withLock { $0.unavailable[format].map(DumpAvailability.unavailable) ?? .available }
    }

    func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: FileDescriptor, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let (contents, steps) = state.withLock { state in
            state.dumped.append(Dumped(request: request, config: config))
            return (state.contents, state.progress)
        }
        _ = try file.writeAll(contents.utf8)
        steps.forEach(progress)
        try await enter(.dump)
        return state.withLock(\.report)
    }

    func availability(restoring file: FileDescriptor, for config: ConnectionConfig) async -> DumpAvailability {
        state.withLock(\.canRestore) ? .available : await availability(of: DumpFormat.supported(by: config.engine)[0], for: config)
    }

    func inspect(_ file: FileDescriptor) async throws -> DumpInspection {
        // It leaves the position at the end.
        _ = try Self.text(of: file)
        try await enter(.inspect)
        return state.withLock(\.inspection)
    }

    func restore(_ file: FileDescriptor, into config: ConnectionConfig, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let contents = try Self.text(of: file)
        let steps = state.withLock { state in
            state.restored.append(Restored(contents: contents, options: options, config: config))
            return state.progress
        }
        steps.forEach(progress)
        try await enter(.restore)
        return state.withLock(\.report)
    }

    /// From the current position.
    private static func text(of file: FileDescriptor) throws -> String {
        var data = Data()
        while true {
            var part = Data(count: 4_096)
            let count = try part.withUnsafeMutableBytes { try file.read(into: $0) }
            guard count > 0 else { return String(decoding: data, as: UTF8.self) }
            data += part.prefix(count)
        }
    }

    private func enter(_ call: Call) async throws {
        let (gate, ignoresCancellation) = state.withLock { ($0.gates.removeValue(forKey: call), $0.ignoresCancellation) }
        await withTaskCancellationHandler { await gate?.wait() } onCancel: {
            state.withLock { $0.cancelled.append(call) }
            if !ignoresCancellation { gate?.open() }
        }
        if Task.isCancelled, !ignoresCancellation { throw state.withLock { $0.failures[call] } ?? DBError.cancelled }
        if let failure = state.withLock({ $0.failures[call] }) { throw failure }
    }
}

/// Copies to a file without a name, as the app does.
final class FakeCopies: RestoreCopying {
    final class Copy: RestoreCopy {
        let file: FileDescriptor
        let size: Int64
        private let onEnd: @Sendable () -> Void

        init(_ file: FileDescriptor, size: Int64, onEnd: @escaping @Sendable () -> Void) { (self.file, self.size, self.onEnd) = (file, size, onEnd) }

        deinit {
            try? file.close()
            onEnd()
        }
    }

    private let folder = TemporaryFolder()
    private let state = Mutex<(alive: Int, gate: Gate?)>((0, nil))

    /// Copies that somebody still has.
    var alive: Int { state.withLock(\.alive) }

    func hold() -> Gate {
        let gate = Gate()
        state.withLock { $0.gate = gate }
        return gate
    }

    func copy(_ file: FileDescriptor) async throws -> Copy {
        let gate = state.withLock { state in
            defer { state.gate = nil }
            return state.gate
        }
        await withTaskCancellationHandler { await gate?.wait() } onCancel: { gate?.open() }
        try Task.checkCancellation()
        let reader = try DumpReader(file), name = FilePath(folder.url.appending(path: UUID().uuidString).path(percentEncoded: false))
        let copy = try FileDescriptor.open(name, .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        unlink(name.string)
        while case let part = try reader.read(upTo: 1 << 20), !part.isEmpty { _ = try copy.writeAll(part) }
        try copy.seek(offset: 0, from: .start)
        state.withLock { $0.alive += 1 }
        return Copy(copy, size: reader.size) { [self] in state.withLock { $0.alive -= 1 } }
    }
}

@MainActor
final class FakeFileChooser: RestoreFileChooser {
    var url: URL?
    /// The user takes a while.
    var gate: Gate?
    private(set) var questions = 0
    private(set) weak var window: NSWindow?
    func chooseFile(for window: NSWindow?) async -> URL? {
        questions += 1
        self.window = window
        await gate?.wait()
        return url
    }
}

@MainActor
final class FakeFinder { var revealed: [URL] = [] }

// MARK: - Steps of the tests

extension Fixture {
    /// Dumps with what the sheet chooses at first, and returns the transfer as soon as it runs.
    @discardableResult
    func dump(to name: String = "shop.dump", _ configure: (DumpDraft) -> Void = { _ in }) async throws -> Transfer {
        if workspace.connection.engine != .memcached, workspace.link.status == .disconnected { try await start() }
        saveLocation.url = folder.url.appending(path: name)
        workspace.perform(.dump)
        guard case .dump(let draft)? = workspace.transfers.sheet else { throw workspace.failure ?? Failure("The sheet did not open.") }
        configure(draft)
        let count = workspace.transfers.all.count
        draft.save()
        try await until { self.workspace.transfers.all.count > count || draft.problem != nil }
        guard let transfer = workspace.transfers.all.last, workspace.transfers.sheet == nil else { throw Failure(draft.problem ?? "The dump did not start.") }
        return transfer
    }

    /// Writes a file and opens it with the sheet of a restore.
    func openDump(_ contents: String = "what the user saw", name: String = "shop.dump") async throws -> RestoreDraft {
        if workspace.link.status == .disconnected { try await start() }
        let url = folder.url.appending(path: name)
        try Data(contents.utf8).write(to: url)
        return try await openDump(at: url)
    }

    func openDump(at url: URL) async throws -> RestoreDraft {
        files.url = url
        workspace.perform(.restore)
        try await until { self.workspace.transfers.sheet != nil || self.workspace.failure != nil }
        guard case .restore(let draft)? = workspace.transfers.sheet else { throw workspace.failure ?? Failure("The sheet did not open.") }
        try await until { !draft.isReading }
        return draft
    }

    func confirm(_ draft: RestoreDraft) throws -> Transfer {
        draft.confirm()
        guard let transfer = workspace.transfers.all.last(where: \.isRestore) else { throw Failure("The restore did not start.") }
        return transfer
    }

    /// The names in the folder where the tests write, without what the stores of the window have there.
    var dumpFiles: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false)).filter { !$0.hasPrefix("history") && $0 != "drafts" }.sorted() } }

    /// Newest first.
    var entries: [HistoryEntry] { get async throws { try await history.page().entries } }
}

extension RestoreDraft {
    var isReading: Bool { if case .reading = phase { true } else { false } }
    var problem: Failure? { if case .unreadable(let failure) = phase { failure } else { nil } }
}

extension Transfer {
    func settled() async throws { try await until { !self.isRunning } }
}
