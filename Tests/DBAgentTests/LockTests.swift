import DBCore
import Foundation
import Testing
@testable import DBAgent

/// Requests that arrive while the whole app is locked (LOCK-5, LOCK-6).
struct LockTests {
    @Test func unlockingComesFirstAndDoesNotApprove() async throws {
        let harness = Harness(isLocked: true)
        let steps = Recorder<AgentProgress>()
        async let reply = harness.query(onProgress: steps.add)
        #expect(try await harness.lock.window.question() == StubInspector.peer)
        #expect(harness.authority.window.questions.isEmpty)
        harness.lock.window.answer(0, nil)
        _ = try await harness.authority.window.question()
        #expect(harness.sessions.opened.isEmpty)
        try await harness.authority.approve()
        _ = try await reply
        #expect(steps.values == [.waitingForUnlock, .waitingForApproval, .connecting, .running])
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 1)])
    }

    @Test(arguments: [DenialReason.deniedByUser, .expired, .authenticationUnavailable, .appLocked])
    func notUnlockingEndsAsLocked(_ reason: DenialReason) async throws {
        let harness = Harness(isLocked: true)
        harness.lock.window.answer { _ in reason }
        let error = try #require(await failure { try await harness.query() })
        #expect(error.code == .appLocked)
        #expect(error.code.exitCode == 3)
        #expect(await failure { try await harness.send(.connections) }?.code == .appLocked)
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.denied(.appLocked))
    }

    @Test func nobodyUnlocksInTime() async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: 0.1), isLocked: true)
        #expect(await failure { try await harness.query() }?.code == .appLocked)
        try await harness.expectNothingRan(.denied(.appLocked))
    }

    /// Not even whether a connection exists.
    @Test func aLockedAppSaysNothingAboutConnections() async throws {
        let harness = Harness(isLocked: true)
        harness.lock.window.answer { _ in .deniedByUser }
        #expect(await failure { try await harness.query(on: "never") } == AgentError(.appLocked))
        #expect(harness.audit.records.map(\.connectionID) == [nil])
    }

    @Test func statusNeverAsksToUnlock() async throws {
        let harness = Harness(isLocked: true)
        #expect(try await harness.send(.status) == .status(AgentStatus(version: AppIdentity.version, isLocked: true, isPaused: false, pendingRequests: 0)))
        #expect(harness.lock.window.questions.isEmpty)
    }

    @Test func connectionsAreListedAfterUnlocking() async throws {
        let harness = Harness(isLocked: true)
        async let reply = harness.send(.connections)
        _ = try await harness.lock.window.question()
        harness.lock.window.answer(0, nil)
        guard case .connections(let connections) = try await reply else { throw NeverHappened(description: "The reply is not a list") }
        #expect(connections.map(\.alias) == ["shop"])
    }

    @Test func leavingWhileLockedClosesTheWindow() async throws {
        let harness = Harness(isLocked: true)
        let query = harness.start()
        _ = try await harness.lock.window.question()
        query.cancel()
        try await eventually("the window is closed") { harness.lock.window.cancelledCount == 1 }
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
    }

    @Test func lockingDeniesWhatWaitsForApproval() async throws {
        let harness = Harness()
        let queries = [harness.start(), harness.start()]
        try await eventually("both wait") { (try? await harness.send(.status)) == .status(.pending(2)) }
        harness.lock.set(isLocked: true)
        await harness.broker.denyPending(.appLocked)
        for query in queries { #expect(await failure { try await query.value }?.code == .appLocked) }
        try await eventually("the window is closed") { harness.authority.window.openCount == 0 }
        try await harness.expectNothingRan(.denied(.appLocked), .denied(.appLocked))
    }

    @Test func requestsThatWaitForTheUnlockSurviveALock() async throws {
        let harness = Harness(isLocked: true)
        harness.authority.approveAll()
        let query = harness.start()
        _ = try await harness.lock.window.question()
        await harness.broker.denyPending(.appLocked)
        harness.lock.window.answer(0, nil)
        _ = try await query.value
        // "Deny all" does include them.
        harness.lock.set(isLocked: true)
        let denied = harness.start()
        _ = try await harness.lock.window.question(1)
        await harness.broker.denyPending(.deniedByUser)
        #expect(await failure { try await denied.value }?.code == .appLocked)
    }

    /// The app locks without telling the broker: the last check before running still sees it.
    @Test func lockingWhileItIsApprovedStopsIt() async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        harness.lock.set(isLocked: true)
        try await harness.authority.approve()
        #expect(await failure { try await query.value }?.code == .appLocked)
        try await harness.expectNothingRan(.denied(.appLocked))
    }

    /// One unlock is enough for everyone who was waiting.
    @Test func oneUnlockServesAllTheRequests() async throws {
        let harness = Harness(isLocked: true)
        harness.authority.approveAll()
        let queries = (0..<4).map { _ in harness.start() }
        try await eventually("all wait") {
            (try? await harness.send(.status)) == .status(AgentStatus(version: AppIdentity.version, isLocked: true, isPaused: false, pendingRequests: 4))
        }
        harness.lock.window.answer(0, nil)
        for query in queries { _ = try await query.value }
        #expect(harness.lock.window.questions.count == 1)
    }

    @Test func aRunningStatementSurvivesALock() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in
            harness.lock.set(isLocked: true)
            await harness.broker.denyPending(.appLocked)
            return [ResultSet(commandTag: "SELECT 0")]
        }
        #expect(try await harness.query().results.map(\.commandTag) == ["SELECT 0"])
    }
}
