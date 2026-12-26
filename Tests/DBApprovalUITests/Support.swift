import AppKit
import DBCore
import DBDesign
import DBPolicy
import DBStore
import Foundation
import SwiftUI
import Synchronization
import System
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// Stands for the sensor and the password dialog of a Mac. The test answers them.
@MainActor
final class FakeDevice {
    var problem: BiometryProblem?
    var showsSystemView = false
    private(set) var contexts: [FakeContext] = []

    func authenticator() -> BiometricAuthenticator {
        BiometricAuthenticator { [self] in
            let context = FakeContext(device: self)
            contexts.append(context)
            return context
        }
    }

    /// Contexts that wait for the user now.
    var asking: [FakeContext] { contexts.filter(\.isAsking) }
    /// Whether macOS asks in its own dialog, and not in the window of the app.
    var isInDialog: Bool { asking.contains { !$0.isInWindow } }
    var isSensorOn: Bool { asking.contains { $0.method == .biometrics } }
    var methods: [AuthenticationMethod] { contexts.compactMap(\.method) }

    func answer(_ outcome: AuthenticationOutcome, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try #require(asking.last, "Nothing asks the user", sourceLocation: sourceLocation).answer(outcome)
    }
}

@MainActor
final class FakeContext: AuthenticationContext {
    private unowned let device: FakeDevice
    private var continuation: CheckedContinuation<AuthenticationOutcome, Never>?
    private(set) var method: AuthenticationMethod?
    private(set) var reason: String?
    private(set) var isInvalidated = false
    private let view: NSView?
    /// Asking for the view stops macOS from showing its dialog.
    private(set) var isInWindow = false
    var sensorView: NSView? {
        isInWindow = true
        return view
    }
    /// Like a system that never confirms that it stopped.
    var ignoresInvalidation = false

    init(device: FakeDevice) {
        self.device = device
        view = device.showsSystemView ? DeviceAuthenticationContext().sensorView : nil
    }

    var biometryProblem: BiometryProblem? { device.problem }
    var isAsking: Bool { continuation != nil }

    func evaluate(_ method: AuthenticationMethod, reason: String) async -> AuthenticationOutcome {
        #expect(self.method == nil, "A context was used twice")
        guard !isInvalidated else { return .cancelled }
        self.method = method
        self.reason = reason
        return await withCheckedContinuation { continuation = $0 }
    }

    func invalidate() {
        isInvalidated = true
        if !ignoresInvalidation { answer(.cancelled) }
    }

    func answer(_ outcome: AuthenticationOutcome) {
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(returning: outcome)
    }
}

/// Time that only moves when the test says so.
final class FakeClock: Sendable {
    private struct State {
        /// Starts now, because the broker uses the time of the system.
        var now = Date()
        var sleepers: [UUID: (deadline: Date, continuation: CheckedContinuation<Void, any Error>)] = [:]
    }
    private let state = Mutex(State())

    var now: Date { state.withLock { $0.now } }
    var time: Timekeeper { Timekeeper(now: { self.now }, sleep: { try await self.sleep($0) }) }

    private func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.sleepers[id] = ($0.now.addingTimeInterval(duration / .seconds(1)), continuation) }
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: { cancel(id) }
    }

    private func cancel(_ id: UUID) { state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError()) }

    /// Moves in small steps, and lets everything that was waiting run after each one.
    @MainActor
    func advance(_ duration: Duration) async {
        let end = now.addingTimeInterval(duration / .seconds(1))
        await settle()
        while true {
            let next = state.withLock { state in state.sleepers.values.map(\.deadline).min() }
            guard let next, next <= end else { break }
            let due = state.withLock { state in
                state.now = max(state.now, next)
                let due = state.sleepers.filter { $0.value.deadline <= state.now }
                for id in due.keys { state.sleepers[id] = nil }
                return due.values.map(\.continuation)
            }
            for continuation in due { continuation.resume() }
            await settle()
        }
        state.withLock { $0.now = end }
        await settle()
    }
}

/// Lets the tasks that are ready run.
@MainActor
func settle() async {
    for _ in 0..<40 { await Task.yield() }
}

struct Timeout: Error, CustomStringConvertible { var description: String }

/// For work that leaves the main actor.
@MainActor
func eventually(_ what: String, _ condition: @MainActor () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw Timeout(description: "Never happened: \(what)") }
        try await Task.sleep(for: .milliseconds(5))
    }
}

final class StubPolicies: AgentPolicyProviding {
    private let policy: Mutex<AgentPolicy>
    init(_ policy: AgentPolicy = AgentPolicy()) { self.policy = Mutex(policy) }
    func currentPolicy() async -> AgentPolicy { policy.withLock { $0 } }
    func pause(because alarm: AgentAlarm) async { policy.withLock { $0.isPaused = true } }
}

// MARK: Samples

let terminal = "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"

func makePeer(_ names: [String] = [AppIdentity.cliName, "zsh", "claude", "zsh", "Terminal"], folder: String? = "/Users/ada/dev/shop-api") -> PeerIdentity {
    PeerIdentity(chain: names.enumerated().map { PeerProcess(pid: Int32(4_000 - $0.offset), name: $0.element, path: $0.element == "Terminal" ? terminal : nil) },
                 workingDirectory: folder)
}

/// An agent that lasts longer than one request, and the terminal of the user.
let lastingAgent = PeerAnchor(process: .init(pid: 3_998, startedAt: 1, path: "/opt/claude"), name: "claude")
let lastingTerminal = PeerAnchor(process: .init(pid: 3_999, startedAt: 1, path: "/bin/zsh"), name: "zsh", isTerminal: true)

func makeConnection(_ name: String = "Shop", engine: Engine = .postgres, database: String? = "shop", environment: ConnectionEnvironment = .local,
                    access: AgentAccess = .readOnly, alias: String = "shop") -> ConnectionConfig {
    ConnectionConfig(name: name, engine: engine, hosts: [HostPort(host: "db.example.com", port: engine.defaultPort ?? 0)], username: "ada", password: "hunter2",
                     database: database, environment: environment, alias: alias, agentAccess: access)
}

func makeRequest(_ operation: AgentOperation = .query(statement: "SELECT 1"), on connection: ConnectionConfig = makeConnection(), database: String?? = nil,
                 peer: PeerIdentity = makePeer(), reason: String? = nil, now: Date = Date(), limit: TimeInterval = 120) -> ApprovalRequest {
    let assessment = switch operation {
    case .query(let statement): StatementPolicy.assess(statement, engine: connection.engine)
    case .schema: StatementAssessment(kind: .read, statementCount: 1)
    // The words of the broker, so that the panel is tested with them.
    case .dump(let dump, _): TransferChecks.assess(dump ?? DumpRequest(format: .sql))
    case .restore(let source, let options): TransferChecks.assess(source.contents?.inspection ?? DumpInspection(format: .sql), options)
    }
    return ApprovalRequest(receivedAt: now, expiresAt: now.addingTimeInterval(limit), peer: peer, connection: connection,
                           database: database ?? connection.database, operation: operation, access: connection.agentAccess, assessment: assessment,
                           reason: reason, rowLimit: 1_000)
}

let sampleHash = "3f9a2c71b04e8d556a1c0f7be2946d1387c5a90e4bd2f1637798ce0a5b61d42f"

func makeRestore(_ path: String = "/Users/ada/Downloads/shop.dump", size: Int64 = 48_300_000,
                 _ inspection: DumpInspection = DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", database: "shop", objects: ["public.orders", "public.customers"]),
                 options: RestoreOptions = RestoreOptions()) -> AgentOperation {
    .restore(RestoreSource(path: path, size: size, contents: .init(sha256: sampleHash, inspection: inspection)), options: options)
}

/// Dumps and restores without a server.
final class StubDumps: DumpProviding {
    let inspection: DumpInspection
    let restored = Mutex<[Data]>([])
    init(_ inspection: DumpInspection = DumpInspection(format: .postgresCustom, engine: .postgres, objects: ["public.orders"])) { self.inspection = inspection }

    func availability(of format: DumpFormat, for config: ConnectionConfig) async -> DumpAvailability { .available }
    func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: FileDescriptor, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try file.writeAll(Data("a dump".utf8))
        return DumpReport(objects: 2, items: 30, bytes: 6, warnings: ["“audit” was left out, because the user cannot read it."])
    }
    func inspect(_ file: FileDescriptor) async throws -> DumpInspection { inspection }
    func restore(_ file: FileDescriptor, into config: ConnectionConfig, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let input = try DumpReader(file), data = try input.read(exactly: Int(input.size))
        restored.withLock { $0.append(data) }
        return DumpReport(objects: 1, items: 5, bytes: input.size)
    }
}

extension PrivateCopies {
    /// Nothing is copied unless a test restores something.
    static let unused = PrivateCopies(folder: URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appending(path: "approval-ui-copies-\(ProcessInfo.processInfo.processIdentifier)"))
}

// MARK: Snapshots

/// Writes the view in light and dark to `$DEV_OUT/snapshots`, and checks that something was drawn.
@MainActor
func snapshot(_ name: String, size: CGSize, sourceLocation: SourceLocation = #_sourceLocation, @ViewBuilder _ view: () -> some View) async throws {
    for dark in [false, true] {
        let png = await SnapshotRenderer.png(of: view(), size: size, dark: dark, after: .milliseconds(150))
        let image = try #require(NSBitmapImageRep(data: png), sourceLocation: sourceLocation)
        #expect(image.pixelsWide == Int(size.width) * 2, sourceLocation: sourceLocation)
        #expect(hasSeveralColors(image), "\(name) looks blank", sourceLocation: sourceLocation)
        try save(png, as: "\(name)-\(dark ? "dark" : "light")")
    }
}

func save(_ png: Data, as name: String) throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(filePath: environment["DEV_OUT"] ?? environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory)
        .appending(path: "snapshots", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try png.write(to: folder.appending(path: "\(name).png"))
}

/// The height that a view wants for itself, as its panel gives it.
@MainActor
func fittingSize(of view: some View) -> CGSize {
    let host = NSHostingView(rootView: view)
    host.layoutSubtreeIfNeeded()
    return host.fittingSize
}

private func hasSeveralColors(_ image: NSBitmapImageRep) -> Bool {
    var colors = Set<Int>()
    guard let bytes = image.bitmapData else { return false }
    let step = image.bitsPerPixel / 8
    for row in stride(from: 0, to: image.pixelsHigh, by: 3) {
        for column in stride(from: 0, to: image.pixelsWide, by: 3) {
            let pixel = bytes + row * image.bytesPerRow + column * step
            colors.insert(Int(pixel[0]) << 16 | Int(pixel[1]) << 8 | Int(pixel[2]))
            if colors.count >= 8 { return true }
        }
    }
    return false
}

/// Suites that use windows run one test at a time: they share the main thread and wait for SwiftUI.
@MainActor @Suite(.serialized)
struct WindowTests {}

// MARK: Stores

/// A folder that goes away with the test.
final class TemporaryFolder {
    let url: URL
    init() throws {
        // `temporaryDirectory` ignores TMPDIR, which is the only one that a sandbox lets write.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        url = base.appending(path: "approval-ui-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

struct StubDirectory: ConnectionDirectory {
    var connections: [ConnectionConfig]
    func allConnections() async throws -> [ConnectionConfig] { connections }
}

/// The broker gets past the approval, and only the server is missing.
struct NoServer: SessionProviding {
    var error = DBError.connection("There is no server in this test")
    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession { throw error }
}

final class OpenLock: AppLockGate {
    func isLocked() async -> Bool { false }
    func requestUnlock(for peer: PeerIdentity, expiresAt: Date) async -> DenialReason? { nil }
}

final class AuditLog: AuditSink {
    let records = Mutex<[AuditRecord]>([])
    func record(_ record: AuditRecord) async {
        records.withLock { records in
            records.removeAll { $0.id == record.id }
            records.append(record)
        }
    }
}

func makeRecord(_ operation: AgentOperation = .query(statement: "SELECT 1"), on connection: ConnectionConfig = makeConnection(), database: String? = nil, outcome: AuditOutcome = .succeeded(rows: 1),
                peer: PeerIdentity = makePeer(), reason: String? = nil, date: Date = Date(), duration: TimeInterval? = 0.024, wasAnswered: Bool? = nil, transfer: AgentTransfer? = nil,
                stop: AuditRecord.Stop? = nil) -> AuditRecord {
    AuditRecord(id: UUID(), date: date, peer: peer, connectionID: connection.id, connectionName: connection.name, database: database, operation: operation, reason: reason,
                outcome: outcome, duration: duration, wasAnswered: wasAnswered, transfer: transfer, stop: stop)
}

/// A Keychain that refuses.
struct BrokenBackend: VaultBackend {
    var error: VaultError
    func load() throws -> Data? { throw error }
    func save(_ data: Data) throws { throw error }
}

/// The broker, as this module sees it.
actor FakePending: PendingApprovals {
    private(set) var denials: [DenialReason] = []
    private var observers: [AsyncStream<Int>.Continuation] = []

    func pendingRequests() async -> AsyncStream<Int> {
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self)
        observers.append(continuation)
        return stream
    }
    func denyPending(_ reason: DenialReason) async {
        denials.append(reason)
    }
    func set(count: Int) { for observer in observers { observer.yield(count) } }
}

@MainActor
final class FakeCurtain: LockCurtain {
    private(set) var isLowered = false
    private(set) var isFloating = false
    private(set) var raiseCount = 0
    private(set) var lowerCount = 0
    /// How many times the window came over the other apps.
    private(set) var floatCount = 0

    func lower(for lock: AppLock, isFloating: Bool) {
        isLowered = true
        lowerCount += 1
        if isFloating, !self.isFloating { floatCount += 1 }
        self.isFloating = isFloating
    }
    func raise() {
        isLowered = false
        isFloating = false
        raiseCount += 1
    }
}

/// A Mac where another app can be in front.
@MainActor
final class FakeForeground {
    var isActive = false
    /// macOS does not always let an app come to the front.
    var allowsActivation = true
    private(set) var requests = 0
    /// How many times the front was given back.
    private(set) var returns = 0
    private(set) var focus: FocusKeeper!

    init() {
        focus = FocusKeeper(Foreground(
            isActive: { [self] in isActive },
            activate: { [self] in
                requests += 1
                if allowsActivation { isActive = true }
            },
            wayBack: { [self] in
                isActive ? nil : { [self] in
                    returns += 1
                    isActive = false
                }
            }))
    }
}

/// Plain writes: the sandbox refuses the atomic ones of `createFile`.
func makeFile(at url: URL, _ contents: String = "", isExecutable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
    try #require(chmod(url.path(percentEncoded: false), isExecutable ? 0o755 : 0o644) == 0)
}
