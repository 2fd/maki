import AppKit
import DBCore
import DBDesign
import DBStore
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import DBConnectionsUI

/// Suites that use windows run one test at a time: they share the main thread and wait for SwiftUI.
@MainActor @Suite(.serialized)
struct WindowTests {}

// MARK: Data

func makeConnection(_ name: String, engine: Engine = .postgres, host: String = "db.example.com", port: Int? = nil, password: String? = "hunter2",
                    database: String? = "shop", environment: ConnectionEnvironment = .development, color: ConnectionColor = .gray,
                    group: String? = nil, access: AgentAccess = .readOnly) -> ConnectionConfig {
    ConnectionConfig(name: name, engine: engine, hosts: [HostPort(host: host, port: port ?? engine.defaultPort ?? 0)], username: "ada", password: password,
                     database: database, environment: environment, color: color, group: group, alias: ConnectionAlias.slugify(name), agentAccess: access)
}

// MARK: Fakes

/// Opens sessions that only answer to a ping, as the test decides.
final class FakeSessions: SessionProviding {
    struct State {
        var info = ServerInfo(product: "PostgreSQL", version: "17.2")
        var openError: DBError?
        var pingError: DBError?
        /// Only for the sessions of agents.
        var agentError: DBError?
        var guarantee = ReadOnlyGuarantee.unchecked
        var access: UserAccess?
        /// Holds `openSession` until it is false.
        var isStuck = false
        var opened: [ConnectionConfig] = []
        var purposes: [SessionPurpose] = []
        var closedCount = 0
    }
    let state = Mutex(State())

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var opened: [ConnectionConfig] { state.withLock { $0.opened } }
    var purposes: [SessionPurpose] { state.withLock { $0.purposes } }
    var closedCount: Int { state.withLock { $0.closedCount } }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        state.withLock { $0.opened.append(config); $0.purposes.append(purpose) }
        // Deliberately deaf to cancellation, as a badly behaved driver would be.
        while state.withLock({ $0.isStuck }) { await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value }
        if let error = state.withLock({ $0.openError }) { throw error }
        if case .agent = purpose, let error = state.withLock({ $0.agentError }) { throw error }
        return FakeSession(engine: config.engine, purpose: purpose, owner: self)
    }
}

actor FakeSession: DatabaseSession {
    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose
    private let owner: FakeSessions

    init(engine: Engine, purpose: SessionPurpose, owner: FakeSessions) {
        self.engine = engine
        self.purpose = purpose
        self.owner = owner
    }

    var serverInfo: ServerInfo { owner.state.withLock { $0.info } }
    var currentDatabase: String? { nil }
    var readOnlyGuarantee: ReadOnlyGuarantee { owner.state.withLock { $0.guarantee } }
    func userAccess() async throws -> UserAccess? { owner.state.withLock { $0.access } }
    var isAlive: Bool { true }
    func ping() async throws { if let error = owner.state.withLock({ $0.pingError }) { throw error } }
    func close() async { owner.state.withLock { $0.closedCount += 1 } }
    func cancel() async {}

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] { throw DBError.unsupported("fake") }
    func listDatabases() async throws -> [String] { [] }
    func useDatabase(_ name: String) async throws { throw DBError.unsupported("fake") }
    func listSchemas() async throws -> [String] { [] }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw DBError.unsupported("fake") }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { throw DBError.unsupported("fake") }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw DBError.unsupported("fake") }
    func preview(_ changes: ChangeSet) async throws -> [String] { [] }
    func apply(_ changes: ChangeSet) async throws { throw DBError.unsupported("fake") }
}

final class FailingVault: VaultBackend {
    let error = Mutex<VaultError?>(nil)
    private let inner = InMemoryVaultBackend()
    func load() throws -> Data? {
        if let error = error.withLock({ $0 }) { throw error }
        return inner.load()
    }
    func save(_ data: Data) throws {
        if let error = error.withLock({ $0 }) { throw error }
        inner.save(data)
    }
}

/// Lets the first connections in without asking.
@MainActor
private final class Door {
    var authorize: (AgentAccessIncrease) -> Bool = { _ in true }
}

/// The window model with everything around it replaced.
@MainActor
final class Fixture {
    let sessions = FakeSessions()
    let vault = FailingVault()
    let repository: ConnectionRepository
    private(set) var model: ConnectionsModel!
    var clipboard: String?
    var copied: [(text: String, isSecret: Bool)] = []
    var opened: [String] = []
    var deleted: [UUID] = []
    var confirms = true
    var authorizations: [AgentAccessIncrease] = []

    init(_ connections: [ConnectionConfig] = [], standardDuration: ApprovalDuration = .once) async throws {
        let door = Door()
        repository = ConnectionRepository(vault: ConnectionVault(backend: vault), standardDuration: { standardDuration }) { door.authorize($0) }
        for connection in connections { try await repository.add(connection) }
        door.authorize = { [unowned self] increase in
            authorizations.append(increase)
            return confirms
        }
        let clipboard = Clipboard(read: { [unowned self] in self.clipboard }, write: { [unowned self] in copied.append(($0, $1)) })
        model = ConnectionsModel(repository: repository, sessions: sessions, clipboard: clipboard,
                                 onOpen: { [unowned self] in opened.append($0.name) }, onDelete: { [unowned self] in deleted.append($0) })
        if !connections.isEmpty { await model.load() }
    }

    func id(_ name: String) throws -> UUID { try #require(repository.all.first { $0.name == name }).id }

    /// A form for a new connection, or for the one with that name.
    func form(editing name: String? = nil) throws -> ConnectionFormModel {
        if let name { model.edit(try id(name)) } else { model.newConnection() }
        return try #require(model.form)
    }
}

/// Waits until something happens on the main actor. Records an issue after 5 seconds.
@MainActor
func wait(for what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: Snapshots

/// Writes the view in light and dark to `$DEV_OUT/snapshots`, and checks that something was drawn.
@MainActor
func snapshot(_ name: String, size: CGSize, sourceLocation: SourceLocation = #_sourceLocation, @ViewBuilder _ view: () -> some View) async throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(filePath: environment["DEV_OUT"] ?? environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory)
        .appending(path: "snapshots", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for dark in [false, true] {
        let png = await SnapshotRenderer.png(of: view(), size: size, dark: dark, after: .milliseconds(150))
        let image = try #require(NSBitmapImageRep(data: png), sourceLocation: sourceLocation)
        #expect(image.pixelsWide == Int(size.width) * 2, sourceLocation: sourceLocation)
        #expect(image.distinctColors(limit: 8) >= 8, "\(name) looks blank", sourceLocation: sourceLocation)
        try png.write(to: folder.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
    }
}

extension NSBitmapImageRep {
    func distinctColors(limit: Int) -> Int {
        var colors = Set<UInt32>()
        guard let bytes = bitmapData else { return 0 }
        let step = bitsPerPixel / 8
        for row in stride(from: 0, to: pixelsHigh, by: 2) {
            for column in stride(from: 0, to: pixelsWide, by: 2) {
                let pixel = bytes + row * bytesPerRow + column * step
                colors.insert(UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]))
                if colors.count >= limit { return colors.count }
            }
        }
        return colors.count
    }
}

extension NSView {
    func descendants<View: NSView>(_ type: View.Type) -> [View] { subviews.flatMap { ($0 as? View).map { [$0] } ?? $0.descendants(type) } }
}
