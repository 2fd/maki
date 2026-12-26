import DBAgent
import DBApprovalUI
import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBApp

/// The count of what the user approved, whatever order things happen in.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ApprovedRequestsTests {
    /// Answers when the test says so.
    @MainActor
    private final class SlowAuthority: ApprovalAuthority {
        private(set) var asked: [ApprovalRequest] = []
        private var answers: [CheckedContinuation<ApprovalDecision, Never>] = []
        func requestApproval(for request: ApprovalRequest) async -> ApprovalDecision {
            asked.append(request)
            return await withCheckedContinuation { answers.append($0) }
        }
        func answer(_ decision: ApprovalDecision) { answers.removeFirst().resume(returning: decision) }
    }

    private final class Log: AuditSink {
        private let records = Mutex<[AuditRecord]>([])
        func record(_ record: AuditRecord) async { records.withLock { $0.append(record) } }
        var outcomes: [AuditOutcome] { records.withLock { $0.map(\.outcome) } }
    }

    private let authority = SlowAuthority(), log = Log(), requests: ApprovedRequests

    init() { requests = ApprovedRequests(authority: authority, log: log) }

    private func makeRequest(_ operation: AgentOperation = .query(statement: "DELETE FROM carts"), engine: Engine = .postgres) -> ApprovalRequest {
        let connection = makeConnection(engine: engine)
        return ApprovalRequest(receivedAt: .now, expiresAt: .now.addingTimeInterval(120), peer: PeerIdentity(chain: [PeerProcess(pid: 1, name: "claude")]), connection: connection,
                               database: "shop", operation: operation, access: .readWrite, assessment: StatementAssessment(kind: .write, statementCount: 1),
                               reason: "Testing", rowLimit: 10)
    }

    private func ask(_ request: ApprovalRequest) async throws -> Task<ApprovalDecision, Never> {
        let count = authority.asked.count, task = Task { await requests.requestApproval(for: request) }
        try await eventually("it asks") { authority.asked.count > count }
        return task
    }

    private func record(of request: ApprovalRequest, _ outcome: AuditOutcome) -> AuditRecord {
        AuditRecord(id: request.id, date: request.receivedAt, peer: request.peer, connectionID: request.connection.id, connectionName: request.connection.name,
                    operation: request.operation, reason: request.reason, outcome: outcome, duration: 1)
    }

    private func approve(_ request: ApprovalRequest) async throws {
        let answer = try await ask(request)
        authority.answer(.approved(digest: request.digest))
        _ = await answer.value
    }

    /// The user did not approve it, but quitting stops it as well.
    @Test func whatRunsWithoutAskingCountsToo() async throws {
        let request = makeRequest()
        await requests.willRunWithoutAsking(request)
        #expect(requests.running == [.statement] && authority.asked.isEmpty)
        await requests.record(record(of: request, .running))
        #expect(requests.running == [.statement])
        await requests.record(record(of: request, .succeeded(rows: 1)))
        #expect(requests.running.isEmpty)
    }

    // MARK: Stopping (DMP-11)

    /// What it does to the request is a matter of the broker.
    @Test func onlyWhatHasNoTimeLimitCanBeStopped() async throws {
        let restore = AgentOperation.restore(RestoreSource(path: "/tmp/shop.sql", size: 5), options: RestoreOptions())
        for operation in [AgentOperation.dump(DumpRequest(format: .sql), path: "/tmp/shop.sql.partial"), restore] {
            let request = makeRequest(operation, engine: .mysql)
            #expect(requests.stopState(of: request.id) == nil)
            try await approve(request)
            #expect(requests.stopState(of: request.id) == .available)
            requests.stop(request.id)
            #expect(requests.stopState(of: request.id) == .stopping)
            await requests.record(record(of: request, .running))
            #expect(requests.stopState(of: request.id) == .stopping)
            await requests.record(record(of: request, .outcomeUnknown(message: "The user stopped it.")))
            #expect(requests.stopState(of: request.id) == nil && requests.running.isEmpty)
        }
        let statement = makeRequest()
        try await approve(statement)
        requests.stop(statement.id)
        #expect(requests.stopState(of: statement.id) == nil && requests.running == [.statement])
    }

    // MARK: The count

    @Test func countsFromTheApprovalToTheRecord() async throws {
        let request = makeRequest(), answer = try await ask(request)
        #expect(requests.running.isEmpty)
        authority.answer(.approved(digest: request.digest))
        #expect(await answer.value == .approved(digest: request.digest) && requests.running == [.statement])
        await requests.record(record(of: request, .running))
        #expect(requests.running == [.statement])
        await requests.record(record(of: request, .succeeded(rows: 3)))
        #expect(requests.running.isEmpty && log.outcomes == [.running, .succeeded(rows: 3)])
    }

    /// Stopping each of them leaves something else behind.
    @Test func knowsDumpsAndRestores() async throws {
        for (request, work) in [
            (makeRequest(.schema(object: nil)), ApprovedRequests.Work.statement),
            (makeRequest(.dump(DumpRequest(format: .postgresCustom), path: "/tmp/shop.dump.partial")), .dump),
            (makeRequest(.restore(RestoreSource(path: "/tmp/shop.redisdump", size: 5), options: RestoreOptions()), engine: .redis), .restore(.redis)),
        ] {
            let answer = try await ask(request)
            authority.answer(.approved(digest: request.digest))
            _ = await answer.value
            #expect(requests.running == [work])
            await requests.record(record(of: request, .outcomeUnknown(message: "The connection was lost.")))
            #expect(requests.running.isEmpty)
        }
    }

    @Test func aDenialRunsNothing() async throws {
        let answer = try await ask(makeRequest())
        authority.answer(.denied(.deniedByUser))
        #expect(await answer.value == .denied(.deniedByUser) && requests.running.isEmpty)
    }

    /// The broker stops waiting when a request expires or its requester leaves, and drops what is answered later.
    @Test func anApprovalThatArrivesAfterTheEndDoesNotCount() async throws {
        let request = makeRequest(), answer = try await ask(request)
        await requests.record(record(of: request, .denied(.expired)))
        authority.answer(.approved(digest: request.digest))
        _ = await answer.value
        #expect(requests.running.isEmpty)
        #expect(log.outcomes == [.denied(.expired)])
    }
}
