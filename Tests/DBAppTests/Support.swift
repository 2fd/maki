import AppKit
import DBCore
import Foundation
import Synchronization
import System
import Testing
import UniformTypeIdentifiers
@testable import DBAgent
@testable import DBApp
@testable import DBApprovalUI
@testable import DBStore
@testable import DBWorkspaceUI

struct NeverHappened: Error, CustomStringConvertible { let description: String }

/// Long, because all the suites may share one process and one thread pool.
@MainActor
func eventually(_ what: String, within limit: Duration = .seconds(30), _ condition: @MainActor () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw NeverHappened(description: "It never happened that \(what)") }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// What happened, in order.
final class Journal: Sendable {
    private let state = Mutex<[String]>([])
    var entries: [String] { state.withLock { $0 } }
    func add(_ entry: String) { state.withLock { $0.append(entry) } }
    func contains(_ entry: String) -> Bool { entries.contains(entry) }
}

/// A folder that goes away with the test.
final class TemporaryFolder {
    let url: URL
    init() throws {
        // `temporaryDirectory` ignores TMPDIR, which is the only one that a sandbox lets write.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        url = base.appending(path: "app-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

func makeConnection(_ name: String = "Shop", engine: Engine = .postgres, access: AgentAccess = .readWrite) -> ConnectionConfig {
    ConnectionConfig(name: name, engine: engine, hosts: [HostPort(host: "db.example.com", port: engine.defaultPort ?? 0)], username: "ada", password: "hunter2",
                     database: "shop", alias: ConnectionAlias.slugify(name), agentAccess: access)
}

func makeService(_ service: ConnectionService, _ name: String = "Edge", access: AgentAccess = .readOnly) -> ConnectionConfig {
    ConnectionConfig(name: name, engine: service.engine, hosts: service.hasHost ? [HostPort(host: "db.example.com", port: 443)] : [], password: "hunter2",
                     alias: ConnectionAlias.slugify(name), agentAccess: access, service: service)
}

// MARK: Server

/// A server that is far away. Statements with “sleep” last until they are stopped, and the order to stop takes a while to arrive.
/// As with the real drivers, only the end of the statement tells that it did.
final class RemoteServer: SessionProviding {
    let journal = Journal()
    let stopDelay: Duration
    /// Before a session opens.
    let connectDelay: Duration
    /// Dumps and restores last until they are stopped too.
    let holdsDumps: Bool

    init(stopDelay: Duration = .zero, connectDelay: Duration = .zero, holdsDumps: Bool = false) {
        self.stopDelay = stopDelay
        self.connectDelay = connectDelay
        self.holdsDumps = holdsDumps
    }

    func marked(_ config: ConnectionConfig) async throws -> ConnectionConfig {
        guard case .file(var file) = config.service else { return config }
        file.mark = "of the server"
        var config = config
        config.service = .file(file)
        return config
    }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        // Without looking whether it was cancelled, as a driver that has just finished its login.
        await Task { [connectDelay] in try? await Task.sleep(for: connectDelay) }.value
        journal.add("opened")
        return switch config.engine {
        case .redis, .memcached: RemoteKeys(self, config, purpose)
        // Its dumps need no tools of this Mac.
        case .mysql: RemoteTables(self, config, purpose)
        case .bigquery: RemoteWarehouse(self, config, purpose)
        case .postgres, .sqlite, .mongodb: RemoteSession(self, config, purpose)
        }
    }

    fileprivate func execute(_ text: String) async throws -> [ResultSet] {
        journal.add("running \(text)")
        // As the driver of D1 does (D1-2).
        if text.contains("changes_data") { throw DBError.server(ServerError(message: "It changed the database.", code: ServerError.readChangedDatabase)) }
        guard text.contains("sleep") else { return [ResultSet(commandTag: "OK")] }
        // It ends by itself at some point, so that a test that forgets to stop it fails instead of hanging.
        try? await Task.sleep(for: .seconds(40))
        await Task { [stopDelay] in try? await Task.sleep(for: stopDelay) }.value
        journal.add("stopped \(text)")
        throw DBError.cancelled
    }
}

class RemoteSession: DatabaseSession, @unchecked Sendable {
    fileprivate let server: RemoteServer
    let engine: Engine
    let purpose: SessionPurpose

    fileprivate init(_ server: RemoteServer, _ config: ConnectionConfig, _ purpose: SessionPurpose) {
        self.server = server
        engine = config.engine
        self.purpose = purpose
    }

    var serverInfo: ServerInfo { get async { ServerInfo(product: "Stub", version: "1") } }
    var currentDatabase: String? { get async { "shop" } }
    var isAlive: Bool { get async { !server.journal.contains("closed") } }
    var readOnlyGuarantee: ReadOnlyGuarantee { get async { .server(reason: "The stub refuses changes.") } }
    var chargesForReading: Bool { get async { engine == .mongodb } }
    func userAccess() async throws -> UserAccess? { engine == .mongodb ? .readOnly : nil }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] { try await server.execute(text) }
    func cancel() async {}
    func ping() async throws {}
    func close() async { server.journal.add("closed") }
    func listDatabases() async throws -> [String] { ["shop"] }
    func useDatabase(_ name: String) async throws {}
    func listSchemas() async throws -> [String] { [] }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw DBError.unsupported("The stub has no tables.") }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { ResultSet() }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw DBError.unsupported("The stub has no tables.") }
    func preview(_ changes: ChangeSet) async throws -> [String] { [] }
    func apply(_ changes: ChangeSet) async throws {}
}

final class RemoteKeys: RemoteSession, KeyValueSession, @unchecked Sendable {
    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage { KeyPage(keys: [], nextCursor: nil) }
    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? { nil }
    func mutate(_ mutation: KeyMutation) async throws { server.journal.add("mutated") }
}

/// As the driver of BigQuery (BQ-2).
final class RemoteWarehouse: RemoteSession, QueryEstimating, @unchecked Sendable {
    static let estimate = QueryEstimate(scan: .atMost(5 << 20), cost: .init(amount: 0.01), billingProject: "acme", region: "US", kind: .read, statementType: "SELECT")
    func estimate(_ text: String) async throws -> QueryEstimate {
        server.journal.add("estimated \(text)")
        return Self.estimate
    }
}

final class RemoteTables: RemoteSession, DumpingSession, @unchecked Sendable {
    static let dump = """
        -- MySQL dump 10.13  Distrib 9.1.0
        CREATE TABLE `carts` (`id` int) ENGINE=InnoDB;
        INSERT INTO `carts` VALUES (1);
        -- Dump completed on 2026-12-22 10:00:00

        """

    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try output.write(Self.dump)
        progress(DumpProgress(current: "carts", bytes: output.bytes))
        try await work("dump")
        return DumpReport(objects: 1, items: 1, bytes: output.bytes)
    }

    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let contents = String(decoding: try input.read(exactly: Int(input.size)), as: UTF8.self)
        progress(DumpProgress(current: "carts", bytes: 1, totalBytes: input.size))
        try await work("restore")
        server.journal.add("restored \(contents)")
        return DumpReport(objects: 1, items: 1, bytes: input.size)
    }

    private func work(_ name: String) async throws { _ = try await server.execute(server.holdsDumps ? "\(name) sleep" : name) }
}

// MARK: User

/// A finger that is always the right one.
@MainActor
final class WillingContext: AuthenticationContext {
    let biometryProblem: BiometryProblem? = nil
    let sensorView: NSView? = nil
    func evaluate(_ method: AuthenticationMethod, reason: String) async -> AuthenticationOutcome { .succeeded }
    func invalidate() {}
}

/// The lock window, without a window.
@MainActor
final class NoCurtain: LockCurtain {
    private(set) var isLowered = false
    func lower(for lock: AppLock, isFloating: Bool) {
        isLowered = true
        lock.windowFrontChanged(true)
        lock.windowVisibilityChanged(true)
    }
    func raise() { isLowered = false }
}

/// The panel of an approval, without a panel.
@MainActor
final class NoPresenter: ApprovalPresenter {
    /// Nobody answers.
    var isUserAway = false
    private(set) var model: ApprovalModel?
    func present(_ model: ApprovalModel) {
        self.model = model
        guard !isUserAway else { return }
        model.flow.frontChanged(true)
        model.visibilityChanged(true)
    }
    func dismiss() {}
}

/// Chooses in the panels for files.
@MainActor
final class NoPanels: SaveLocationChooser, RestoreFileChooser {
    var url: URL?
    private(set) var notices: [Notice] = []
    func read(_ notice: Notice) -> Bool {
        notices.append(notice)
        return true
    }
    func chooseLocation(suggestedName: String, type: UTType) async -> URL? { url }
    func chooseFile(for window: NSWindow?) async -> URL? { url }
}

// MARK: App

/// A Keychain that counts how many times it is read.
final class CountingVault: VaultBackend {
    private let state: Mutex<(data: Data?, reads: Int)>
    private let error: VaultError?

    init(_ data: Data? = nil, error: VaultError? = nil) {
        state = Mutex((data, 0))
        self.error = error
    }

    var reads: Int { state.withLock { $0.reads } }

    func load() throws -> Data? {
        let data = state.withLock { state in
            state.reads += 1
            return state.data
        }
        if let error { throw error }
        return data
    }

    func save(_ data: Data) throws { state.withLock { $0.data = data } }
}

/// The whole app but for what is on screen. Nothing here shows a window: they wait until `Windows.connect` is called, and the tests give
/// it a function that only takes notes.
@MainActor
final class AppFixture {
    let folder: TemporaryFolder
    let server: RemoteServer
    let vault: CountingVault
    let curtain = NoCurtain()
    let presenter = NoPresenter()
    let panels = NoPanels()
    let services: AppServices
    private let suite = "app-tests-\(UUID().uuidString)"

    /// - Parameter sessions: instead of the ones of `server`.
    init(_ connections: [ConnectionConfig] = [], server: RemoteServer = RemoteServer(), sessions: (any SessionProviding)? = nil, isLocked: Bool = false, vaultError: VaultError? = nil, patience: Duration = .seconds(10),
         updates: Updater.Surroundings? = nil, question: @escaping @MainActor (Notice) -> Bool = { _ in true }) async throws {
        let stored = InMemoryVaultBackend(), writer = ConnectionVault(backend: stored)
        let repository = ConnectionRepository(vault: writer) { _ in true }
        for connection in connections { try await repository.add(connection) }
        if isLocked { try await writer.setSetting(Data(#"{"isEnabled":true}"#.utf8), for: AppLock.settingKey) }

        folder = try TemporaryFolder()
        vault = CountingVault(stored.load(), error: vaultError)
        self.server = server
        let curtain = curtain, presenter = presenter, panels = panels, journal = server.journal
        let defaults = try #require(UserDefaults(suiteName: suite))
        services = AppServices(AppServices.Surroundings(
            vault: vault, sessions: sessions ?? server, closeTunnels: { journal.add("tunnels closed") }, authenticator: BiometricAuthenticator { WillingContext() },
            folder: folder.url, defaults: defaults, commandLineTool: URL(filePath: "/nowhere/makisql"), patience: patience, updates: updates,
            panels: AppServices.Panels(
                lock: { AppLock(vault: $0, policies: $1, authenticator: $2, curtain: curtain, time: .system, focus: FocusKeeper(.nobody), workspace: NotificationCenter()) },
                approvals: { ApprovalCoordinator(authenticator: $1, policies: $0, time: .system, presenter: presenter) },
                saveLocation: panels, restoreFiles: panels, notice: { panels.read($0) }, question: question)))
    }

    isolated deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    /// A window with a statement that does not end by itself.
    func runSlowQuery(on connection: ConnectionConfig) async throws {
        services.workspaces.open(connection)
        let workspace = try #require(services.workspaces.all[connection.id])
        workspace.start()
        workspace.newQuery(text: "SELECT pg_sleep(60)")
        workspace.perform(.runAll)
        try await eventually("the query runs") { server.journal.contains("running SELECT pg_sleep(60)") }
    }

    /// The window of a connection, as soon as it is connected.
    func window(of connection: ConnectionConfig) async throws -> WorkspaceModel {
        services.workspaces.open(connection)
        let workspace = try #require(services.workspaces.all[connection.id])
        workspace.start()
        try await eventually("it connects") { if case .connected = workspace.link.status { true } else { false } }
        return workspace
    }

    /// A dump that the user starts, with what the sheet offers at first.
    func dump(from workspace: WorkspaceModel, to url: URL) async throws -> Transfer {
        panels.url = url
        workspace.perform(.dump)
        guard case .dump(let draft)? = workspace.transfers.sheet else { throw NeverHappened(description: "The sheet did not open") }
        draft.save()
        try await eventually("it starts") { !workspace.transfers.all.isEmpty }
        return try #require(workspace.transfers.all.last)
    }

    /// The sheet of a restore, when it knows what the file has.
    func openDump(at url: URL, in workspace: WorkspaceModel) async throws -> RestoreDraft {
        panels.url = url
        workspace.perform(.restore)
        try await eventually("the file is read") { if case .restore(let draft)? = workspace.transfers.sheet, case .ready = draft.phase { true } else { false } }
        guard case .restore(let draft)? = workspace.transfers.sheet else { throw NeverHappened(description: "The sheet did not open") }
        return draft
    }

    func file(_ name: String, _ contents: String = RemoteTables.dump) throws -> URL {
        let url = folder.url.appending(path: name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// A statement of an agent, as `makisql` sends it.
    @discardableResult
    func ask(_ statement: String, on alias: String) -> Task<AgentReply, any Error> { ask(.query(statement: statement), on: alias) }

    /// - Parameter file: of a dump or a restore. It is closed at the end.
    @discardableResult
    func ask(_ operation: AgentJob.Operation, on alias: String, with file: FileDescriptor? = nil) -> Task<AgentReply, any Error> {
        let client = AgentClient { [server = services.agents.server] in
            var descriptors: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0, "socketpair failed")
            let far = descriptors[1]
            Task { await server.serve(far) }
            return descriptors[0]
        }
        return Task {
            defer { try? file?.close() }
            return try await client.perform(.run(AgentJob(connection: alias, operation: operation, reason: "Testing")), with: file, onProgress: { _ in })
        }
    }

    /// What the history has on disk.
    func activity(of origin: HistoryOrigin = .agent) async throws -> [HistoryEntry] {
        try await HistoryStore(url: folder.url.appending(path: StoreDatabase.defaultURL.lastPathComponent)).page(matching: HistoryFilter(origin: origin)).entries
    }
}

private extension Foreground {
    /// The tests are never the app in front.
    static let nobody = Foreground(isActive: { false }, activate: {}, wayBack: { nil })
}
