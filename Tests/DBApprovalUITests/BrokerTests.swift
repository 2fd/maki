import DBCore
import Foundation
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// The coordinator and the lock behind the real broker.
@MainActor
struct BrokerTests {
    private let harness = ApprovalHarness()
    private let log = AuditLog()
    private let broker: AgentBroker

    init() {
        broker = AgentBroker(connections: StubDirectory(connections: [makeConnection()]), policies: StubPolicies(), authority: harness.coordinator, lock: OpenLock(),
                             sessions: NoServer(), dumps: StubDumps(), copies: .unused, audit: log)
        harness.coordinator.connect(to: broker)
    }

    private func send(_ statement: String) -> Task<AgentErrorCode?, Never> {
        Task {
            do throws(AgentError) {
                _ = try await broker.handle(.run(AgentJob(connection: "shop", operation: .query(statement: statement))), from: makePeer(), progress: { _, _ in })
                return nil
            } catch { return error.code }
        }
    }

    @Test func anApprovalPassesTheCheckOfTheBroker() async throws {
        let reply = send("SELECT 1")
        try await eventually("it is shown") { harness.presenter.current != nil }
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
        // It got past the approval, and only the server was missing.
        #expect(await reply.value == .connectionFailed)
    }

    @Test func denyAllShowsNoneOfTheOthers() async throws {
        let replies = (1...4).map { send("SELECT \($0)") }
        try await eventually("all wait") { harness.presenter.current?.waitingCount == 3 }
        harness.presenter.current?.denyAll()
        for reply in replies { #expect(await reply.value == .denied) }
        #expect(harness.presenter.shown.count == 1)
        #expect(log.records.withLock { $0.map(\.outcome) } == Array(repeating: .denied(.deniedByUser), count: 4))
        try await eventually("the panel is closed") { harness.presenter.current == nil }
        #expect(harness.device.asking.isEmpty)
    }

    @Test func aRequesterThatLeavesLetsTheNextOneIn() async throws {
        let first = send("SELECT 1")
        try await eventually("the first is shown") { harness.presenter.current != nil }
        let second = send("SELECT 2")
        try await eventually("the second waits") { harness.presenter.current?.waitingCount == 1 }
        first.cancel()
        #expect(await first.value == .requesterDisconnected)
        try await eventually("the second is shown") { harness.presenter.current?.content.subject == .statement("SELECT 2") }
        harness.presenter.current?.deny()
        #expect(await second.value == .denied)
    }
}
