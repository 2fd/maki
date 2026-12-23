import DBCore
import DBNet
import Foundation
import Synchronization
import System
import Testing
@testable import DBDrivers

/// What a tunnel adds to the dumps and restores of a driver, and what it must not do in the middle of them.
@Suite(.timeLimit(.minutes(1))) struct TunneledDumpTests {
    private static let request = DumpRequest(format: .sql, objects: [ObjectRef(name: "users")], content: .dataOnly)
    private static let report = DumpReport(objects: 2, items: 7, bytes: 40, warnings: ["one"])

    /// A session with a real tunnel of a fake `ssh`, and a driver that does what the test says.
    private struct Setup {
        let ssh: FakeSSH
        let driver: StubDumper
        let session: TunneledSession<StubDumper>
        let tunnel: SSHTunnel
        let dials = Counter()
        let input: DumpReader

        init(purpose: SessionPurpose = .interactive(readOnly: false), _ work: @escaping StubDumper.Work) async throws {
            let server = try await FakeListener { _ in try await Task.sleep(for: .seconds(60)) }
            ssh = try FakeSSH(routes: [hidden.description: server.port])
            driver = StubDumper(purpose: purpose, work)
            let pool = TunnelPool(executable: ssh.executable, lingerTime: .milliseconds(100))
            let passage = TunnelPassage(ssh: SSHConfig(host: "bastion"), pool: pool)
            tunnel = try await passage.tunnel(to: hidden)
            session = TunneledSession(TunneledSession.Link(session: driver, server: hidden, passage: passage)) { [dials] in
                dials.add()
                throw DBError.connection("nobody has to dial")
            }
            input = try DumpReader(try FileDescriptor.open(FilePath(ssh.executable.path), .readOnly))
        }

        func dump(_ progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
            try await session.dump(request, to: DumpWriter(input.file), progress: progress)
        }
        func restore(_ options: RestoreOptions = RestoreOptions()) async throws -> DumpReport {
            try await session.restore(DumpInspection(format: .sql), from: input, options: options) { _ in }
        }
    }

    // MARK: The work of the driver

    @Test func theDriverDoesTheWork() async throws {
        let setup = try await Setup { _, work in
            switch work {
            case .dump(let request, let progress):
                #expect(request == Self.request)
                progress(DumpProgress(current: "users", bytes: 3))
            case .restore(let options): #expect(options == RestoreOptions(replacesExisting: true, skipsOwnership: false))
            }
            return Self.report
        }
        let told = Mutex<[DumpProgress]>([])
        #expect(try await setup.dump { progress in told.withLock { $0.append(progress) } } == Self.report)
        #expect(told.withLock { $0 } == [DumpProgress(current: "users", bytes: 3)])
        #expect(try await setup.restore(RestoreOptions(replacesExisting: true, skipsOwnership: false)) == Self.report)
        #expect(await setup.session.isAlive && setup.driver.closeCount == 0)
        #expect(try setup.ssh.launches.count == 1 && setup.dials.value == 0)
    }

    @Test(arguments: [Engine.postgres, .mysql, .redis, .mongodb, .memcached]) func everyDriverThatHasDumpsHasThemThroughATunnel(engine: Engine) async throws {
        let server = try await FakeServers.listener(for: engine), hasDumps = !DumpFormat.supported(by: engine).isEmpty
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory()
        for config in [makeConfig(engine, at: hidden, ssh: "bastion"), makeConfig(engine, at: server.endpoint)] {
            let session = try await factory.openSession(for: config, purpose: .agent(readOnly: false))
            #expect(session is any DumpingSession == hasDumps)
            await session.close()
        }
    }

    // MARK: Failures

    /// The local port says nothing to a person.
    @Test func errorsNameTheServer() async throws {
        let setup = try await Setup { driver, _ in throw DBError.connection("\(driver.endpoint) hung up. Nothing was restored.") }
        setup.driver.endpoint = setup.tunnel.localEndpoint.description
        #expect(try await failure { try await setup.restore() } == .connection("db.internal:7000 hung up. Nothing was restored."))
    }

    /// The driver that is reading a file does not notice, and when it does it could connect to a port that somebody else took.
    @Test(arguments: [SessionPurpose.interactive(readOnly: false), .agent(readOnly: false)])
    func aTunnelThatDropsEndsTheSessionAndIsNotOpenedAgain(purpose: SessionPurpose) async throws {
        let setup = try await Setup(purpose: purpose) { driver, _ in
            while driver.closeCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
            throw DBError.cancelled
        }
        let restoring = Task { try await setup.restore() }
        try await waitUntil { setup.driver.workCount == 1 }
        try await setup.ssh.drop()
        #expect(try await failure { try await restoring.value } == .connection("The SSH tunnel dropped."))
        #expect(try setup.ssh.launches.count == 1 && setup.dials.value == 0)
        #expect(await !setup.session.isAlive)
    }

    @Test(arguments: [DBError.outcomeUnknown("12 statements had run."), .connection("12 statements had run.")])
    func howFarARestoreGotIsNotLost(error: DBError) async throws {
        let ssh = Mutex<FakeSSH?>(nil)
        let setup = try await Setup { _, _ in
            try await ssh.withLock { $0 }?.drop()
            throw error
        }
        ssh.withLock { $0 = setup.ssh }
        #expect(try await failure { try await setup.restore() }.localizedDescription == "12 statements had run. The SSH tunnel dropped.")
        #expect(setup.dials.value == 0)
    }

    /// Other calls of an interactive session would open it again.
    @Test func nothingStartsWithoutTheTunnel() async throws {
        let setup = try await Setup { _, _ in Self.report }
        try await setup.ssh.drop()
        try await waitUntil { !setup.tunnel.isOpen }
        #expect(try await failure { try await setup.dump() } == .connection("The SSH tunnel dropped."))
        await setup.session.close()
        #expect(try await failure { try await setup.dump() } == .connection("The session is closed."))
        #expect(setup.driver.workCount == 0 && setup.dials.value == 0)
    }

    @Test func cancellingReachesTheDriver() async throws {
        let setup = try await Setup { _, _ in
            do { try await Task.sleep(for: .seconds(60)) } catch { throw DBError.cancelled }
            return Self.report
        }
        let dumping = Task { try await setup.dump() }
        try await waitUntil { setup.driver.workCount == 1 }
        dumping.cancel()
        #expect(try await failure { try await dumping.value } == .cancelled)
        #expect(await setup.session.isAlive)
        await setup.session.close()
        try await waitUntil { setup.driver.closeCount == 1 }
    }

    /// The watch over the tunnel must not keep it open.
    @Test func theTunnelClosesAfterTheWork() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), pool = TunnelPool(executable: ssh.executable, lingerTime: .milliseconds(100))
        let driver = StubDumper(purpose: .agent(readOnly: true)) { _, _ in Self.report }
        do {
            let passage = TunnelPassage(ssh: SSHConfig(host: "bastion"), pool: pool)
            _ = try await passage.tunnel(to: hidden)
            let session = TunneledSession(TunneledSession.Link(session: driver, server: hidden, passage: passage)) { throw DBError.cancelled }
            let file = try FileDescriptor.open("/dev/null", .writeOnly)
            defer { try? file.close() }
            _ = try await session.dump(Self.request, to: DumpWriter(file)) { _ in }
            await session.close()
        }
        try await waitUntil { try ssh.running.isEmpty }
    }
}

private final class Counter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}

/// A driver that only dumps.
private final class StubDumper: DumpingSession {
    enum Call: Sendable { case dump(DumpRequest, DumpProgressHandler), restore(RestoreOptions) }
    typealias Work = @Sendable (StubDumper, Call) async throws -> DumpReport

    let engine = Engine.mysql
    let purpose: SessionPurpose
    private let work: Work
    private let state = Mutex((closes: 0, works: 0, endpoint: ""))

    init(purpose: SessionPurpose, _ work: @escaping Work) {
        self.purpose = purpose
        self.work = work
    }

    var closeCount: Int { state.withLock { $0.closes } }
    var workCount: Int { state.withLock { $0.works } }
    var endpoint: String {
        get { state.withLock { $0.endpoint } }
        set { state.withLock { $0.endpoint = newValue } }
    }

    private func run(_ call: Call) async throws -> DumpReport {
        state.withLock { $0.works += 1 }
        return try await work(self, call)
    }

    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport { try await run(.dump(request, progress)) }
    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await run(.restore(options))
    }

    var serverInfo: ServerInfo { ServerInfo(product: "MySQL", version: "8.4") }
    var currentDatabase: String? { "shop" }
    var isAlive: Bool { closeCount == 0 }
    func close() async { state.withLock { $0.closes += 1 } }
    func cancel() async {}
    func ping() async throws {}
    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] { [] }
    func listDatabases() async throws -> [String] { [] }
    func useDatabase(_ name: String) async throws {}
    func listSchemas() async throws -> [String] { [] }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw DBError.cancelled }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { throw DBError.cancelled }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw DBError.cancelled }
    func preview(_ changes: ChangeSet) async throws -> [String] { [] }
    func apply(_ changes: ChangeSet) async throws {}
}
