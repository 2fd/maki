import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

struct NeverHappened: Error, CustomStringConvertible { let description: String }

/// Waits for something that another task does.
func eventually(_ what: String, within limit: Duration = .seconds(10), _ condition: @escaping @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while await !condition() {
        guard ContinuousClock.now < deadline else { throw NeverHappened(description: "It never happened that \(what)") }
        try await Task.sleep(for: .milliseconds(2))
    }
}

/// The `AgentError` that an operation throws, or `nil`.
func failure(_ operation: () async throws -> some Any) async -> AgentError? {
    do { _ = try await operation() } catch { return error as? AgentError }
    return nil
}

func connectedPair() -> (Int32, Int32) {
    var descriptors: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0, "socketpair failed")
    return (descriptors[0], descriptors[1])
}

struct StubInspector: PeerInspecting {
    static let peer = PeerIdentity(chain: [PeerProcess(pid: 10, name: "makisql", path: "/usr/local/bin/makisql"), PeerProcess(pid: 9, name: "claude")], workingDirectory: "/work")
    var identity: PeerIdentity? = Self.peer
    /// `nil` has no limit of its own, because all the clients of a test come from one process.
    var process: @Sendable () -> Int32? = { nil }
    func identify(_ descriptor: Int32) -> PeerIdentity? { identity }
    func process(of descriptor: Int32) -> Int32? { process() }
}

/// The time and the processes that the approvals for a while depend on (APR-9).
final class Later: Sendable {
    private let state = Mutex<(time: Duration, ended: Set<Int32>)>((.zero, []))
    var time: Duration { state.withLock { $0.time } }
    var ended: Set<Int32> { state.withLock { $0.ended } }
    func pass(_ time: Duration) { state.withLock { $0.time += time } }
    func end(_ pid: Int32) { _ = state.withLock { $0.ended.insert(pid) } }
}

/// Collects values from callbacks.
final class Recorder<Value: Sendable>: Sendable {
    private let state = Mutex<[Value]>([])
    var values: [Value] { state.withLock { $0 } }
    func add(_ value: Value) { state.withLock { $0.append(value) } }
}

/// Server, broker and client of the module, with stubs around them, talking over a socket pair.
struct Harness: Sendable {
    static let secret = "hunter2-secret"
    static func connection(_ alias: String = "shop", engine: Engine = .postgres, access: AgentAccess = .readOnly, database: String? = "shop") -> ConnectionConfig {
        ConnectionConfig(name: "Shop \(alias)", engine: engine, hosts: [HostPort(host: "db.internal.example", port: 5432)], username: "root", password: secret,
                         database: database, environment: .staging, alias: alias, agentAccess: access)
    }

    let directory: StubDirectory
    let policies: StubPolicies
    let authority = StubAuthority()
    let lock: StubLock
    let sessions = StubSessions()
    let dumps = StubDumps()
    /// Where the copies of the restores are.
    let copies = TemporaryFolder()
    let audit = StubAudit()
    /// Time that the test adds to the one of the approvals for a while.
    let later = Later()
    let broker: AgentBroker
    let server: AgentServer

    /// The approvals expire soon, so that a test whose window nobody answers fails instead of hanging.
    init(_ connections: [ConnectionConfig] = [connection()], policy: AgentPolicy = AgentPolicy(approvalTimeout: 20), isLocked: Bool = false,
         limits: AgentServer.Limits = AgentServer.Limits(), inspector: any PeerInspecting = StubInspector(), clones: Bool = true, freeSpace: Int64 = .max / 2) {
        directory = StubDirectory(connections)
        policies = StubPolicies(policy)
        lock = StubLock(isLocked: isLocked)
        let store = PrivateCopies(folder: copies.url, maximumBytes: 50_000_000, clones: clones) { _ in freeSpace }
        let transfers = TransferDesk(dumps: dumps, copies: store, pace: .init(news: .milliseconds(10), heartbeat: .milliseconds(200)))
        broker = AgentBroker(connections: directory, policies: policies, authority: authority, lock: lock, sessions: sessions, transfers: transfers, audit: audit,
                             standing: StandingApprovals(now: { [later] in .now + later.time }, isRunning: { [later] in !later.ended.contains($0.pid) }))
        server = AgentServer(broker: broker, inspector: inspector, limits: limits)
    }

    var client: AgentClient {
        AgentClient { [server] in
            let (near, far) = connectedPair()
            Task { await server.serve(far) }
            return near
        }
    }

    func send(_ request: AgentRequest, onProgress: @escaping AgentClient.ProgressHandler = { _ in }) async throws -> AgentReply {
        try await client.perform(request, onProgress: onProgress)
    }

    func query(_ statement: String = "SELECT 1", on connection: String = "shop", database: String? = nil, reason: String? = nil, rowLimit: Int = 1_000,
               timeout: Duration = .seconds(5), onProgress: @escaping AgentClient.ProgressHandler = { _ in }) async throws -> AgentResult {
        let job = AgentJob(connection: connection, operation: .query(statement: statement), database: database, reason: reason, rowLimit: rowLimit, timeout: timeout)
        guard case .result(let result) = try await send(.run(job), onProgress: onProgress) else { throw NeverHappened(description: "The reply is not a result") }
        return result
    }

    /// Starts a query that the test does not wait for.
    func start(_ statement: String = "SELECT 1", on connection: String = "shop") -> Task<AgentResult, any Error> {
        Task { try await query(statement, on: connection) }
    }

    /// The rule behind everything else: without an approval nothing opens a session, and the log has the request exactly once.
    func expectNothingRan(_ outcomes: AuditOutcome..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("the log has \(outcomes.count) records") { audit.records.count { $0.outcome != .running } >= outcomes.count }
        #expect(audit.records.map(\.outcome) == outcomes, sourceLocation: sourceLocation)
        #expect(sessions.opened.isEmpty && dumps.started.isEmpty, sourceLocation: sourceLocation)
    }
}
