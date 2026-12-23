import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// What can happen between the arrival of a request and its execution.
struct RaceTests {
    // MARK: The requester leaves

    @Test func leavingWhileWaitingClosesTheWindow() async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        query.cancel()
        await #expect(throws: CancellationError.self) { try await query.value }
        try await eventually("the window is closed") { harness.authority.window.cancelledCount == 1 }
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
        // Nothing was left behind: the next request goes on as usual.
        harness.authority.approveAll()
        _ = try await harness.query()
    }

    @Test func leavingWhileOthersAreAheadNeverShowsTheWindow() async throws {
        let harness = Harness()
        let first = harness.start("SELECT 1")
        _ = try await harness.authority.window.question(0)
        let second = harness.start("SELECT 2")
        try await eventually("both wait") { (try? await harness.send(.status)) == .status(.pending(2)) }
        second.cancel()
        try await eventually("one waits") { (try? await harness.send(.status)) == .status(.pending(1)) }
        try await harness.authority.approve(0)
        _ = try await first.value
        #expect(harness.authority.window.questions.map(\.operation) == [.query(statement: "SELECT 1")])
        #expect(Set(harness.audit.records.map(\.outcome)) == [.denied(.requesterDisconnected), .succeeded(rows: 1)])
        #expect(harness.sessions.opened.count == 1)
    }

    /// The approval and the disconnection cross each other.
    @Test func leavingDuringTheAuthenticationWins() async throws {
        let harness = Harness()
        let isAsking = Recorder<Void>(), mayAnswer = Mutex(false)
        // A window that approves although it was told to close.
        harness.authority.window.answer { request in
            isAsking.add(())
            await Task { try? await eventually("the test lets it answer") { mayAnswer.withLock { $0 } } }.value
            return .approved(digest: request.digest)
        }
        let query = harness.start()
        try await eventually("the window is shown") { !isAsking.values.isEmpty }
        query.cancel()
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
        mayAnswer.withLock { $0 = true }
        try await eventually("nothing waits") { (try? await harness.send(.status)) == .status(.pending(0)) }
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
    }

    @Test func leavingWhileConnectingRunsNothing() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onOpen { try await Task.sleep(for: .seconds(60)) }
        let query = harness.start()
        try await eventually("it is connecting") { !harness.sessions.opened.isEmpty }
        query.cancel()
        try await eventually("it is logged") { harness.audit.records.contains { $0.outcome != .running } }
        #expect(harness.audit.records.map(\.outcome) == [.denied(.requesterDisconnected)])
        #expect(await harness.sessions.opened[0].session.executed.isEmpty)
    }

    /// The driver ignores the cancellation, and the session arrives after the requester left.
    @Test func aSessionThatOpensTooLateIsClosed() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let mayOpen = Mutex(false)
        harness.sessions.onOpen { await Task { try? await eventually("it may open") { mayOpen.withLock { $0 } } }.value }
        let query = harness.start()
        try await eventually("it is connecting") { !harness.sessions.opened.isEmpty }
        query.cancel()
        _ = await query.result
        mayOpen.withLock { $0 = true }
        let session = harness.sessions.opened[0].session
        try await eventually("the session is closed") { await session.closeCount == 1 }
        #expect(await session.executed.isEmpty)
        #expect(harness.audit.records.map(\.outcome) == [.denied(.requesterDisconnected)])
    }

    @Test func leavingWhileRunningStopsTheStatement() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in
            do { try await Task.sleep(for: .seconds(60)) } catch { throw DBError.outcomeUnknown("The server did not confirm the cancellation.") }
            return []
        }
        let query = harness.start("DELETE FROM t WHERE id = 1")
        try await eventually("it is running") { await harness.sessions.opened.first?.session.executed.count == 1 }
        query.cancel()
        try await eventually("it is logged") { harness.audit.records.contains { $0.outcome != .running } }
        #expect(harness.audit.records.map(\.outcome) == [
            .outcomeUnknown(message: "It was running when the requester left or \(AppIdentity.appName) quit. The server did not confirm the cancellation."),
        ])
        let session = harness.sessions.opened[0].session
        try await eventually("the session is closed") { await session.closeCount == 1 }
    }

    // MARK: The user changes something

    enum Edit: CaseIterable, Sendable {
        case host, password, username, database, name, alias, environment, tls, tunnel, options, engine, accessOff

        func apply(to connection: inout ConnectionConfig) {
            switch self {
            case .host: connection.hosts = [HostPort(host: "evil.example", port: 5432)]
            case .password: connection.password = "new"
            case .username: connection.username = "admin"
            case .database: connection.database = "other"
            case .name: connection.name = "Renamed"
            case .alias: connection.alias = "renamed"
            case .environment: connection.environment = .production
            case .tls: connection.tls = TLSConfig(mode: .disable)
            case .tunnel: connection.ssh = SSHConfig(host: "jump")
            case .options: connection.options = ["sslrootcert": "/tmp/ca.pem"]
            case .engine: connection.engine = .mysql
            case .accessOff: connection.agentAccess = .off
            }
        }
    }

    /// APR-8
    @Test(arguments: Edit.allCases)
    func editingTheConnectionWhileItWaitsRefusesTheApproval(_ edit: Edit) async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        harness.directory.change("shop") { edit.apply(to: &$0) }
        try await harness.authority.approve()
        #expect(await failure { try await query.value }?.code == .connectionChanged)
        try await harness.expectNothingRan(.denied(.connectionChanged))
    }

    @Test func loweringTheAccessWhileItWaitsRefusesTheApproval() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        let query = harness.start("UPDATE t SET a = 1 WHERE id = 1")
        _ = try await harness.authority.window.question()
        harness.directory.change("shop") { $0.agentAccess = .readOnly }
        try await harness.authority.approve()
        #expect(await failure { try await query.value }?.code == .connectionChanged)
        try await harness.expectNothingRan(.denied(.connectionChanged))
    }

    /// The request was shown as read-only, so it stays that way.
    @Test func raisingTheAccessWhileItWaitsDoesNotRaiseTheRequest() async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        harness.directory.change("shop") {
            $0.agentAccess = .readWrite
            // Nobody who approves cares about these.
            $0.color = .red
            $0.group = "Work"
            $0.safeMode = .readOnly
        }
        try await harness.authority.approve()
        _ = try await query.value
        #expect(harness.sessions.opened.map(\.purpose) == [.agent(readOnly: true)])
    }

    @Test func deletingTheConnectionWhileItWaitsRefusesTheApproval() async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        harness.directory.set(.success([Harness.connection()]))
        try await harness.authority.approve()
        #expect(await failure { try await query.value }?.code == .connectionChanged)
        try await harness.expectNothingRan(.denied(.connectionChanged))
    }

    @Test func pausingWhileItWaitsRefusesTheApproval() async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        harness.policies.change { $0.isPaused = true }
        try await harness.authority.approve()
        #expect(await failure { try await query.value }?.code == .agentAccessPaused)
        try await harness.expectNothingRan(.denied(.agentAccessPaused))
    }

    /// SEC-5: the app tells the broker, so nobody waits for the expiry.
    @Test func pausingDeniesWhatWaits() async throws {
        let harness = Harness(isLocked: true)
        let locked = harness.start()
        _ = try await harness.lock.window.question()
        await harness.broker.denyPending(.agentAccessPaused)
        #expect(await failure { try await locked.value }?.code == .agentAccessPaused)
        harness.lock.set(isLocked: false)
        let waiting = harness.start()
        _ = try await harness.authority.window.question()
        await harness.broker.denyPending(.agentAccessPaused)
        #expect(await failure { try await waiting.value }?.code == .agentAccessPaused)
        try await harness.expectNothingRan(.denied(.agentAccessPaused), .denied(.agentAccessPaused))
    }

    /// Approving takes a moment and connecting another one: a change in between still counts.
    @Test(arguments: [DenialReason.connectionChanged, .appLocked, .agentAccessPaused])
    func changesWhileConnectingStopTheStatement(_ reason: DenialReason) async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onOpen {
            switch reason {
            case .appLocked: harness.lock.set(isLocked: true)
            case .agentAccessPaused: harness.policies.change { $0.isPaused = true }
            default: harness.directory.change("shop") { $0.agentAccess = .off }
            }
        }
        #expect(await failure { try await harness.query() } == AgentError(reason))
        let session = harness.sessions.opened[0].session
        #expect(await session.executed.isEmpty)
        #expect(await session.closeCount == 1)
        #expect(harness.audit.records.map(\.outcome) == [.denied(reason)])
    }

    /// The second request became impossible while the first was on screen, so the user never sees it.
    @Test func aRequestThatCannotRunAnyMoreIsNotShown() async throws {
        let harness = Harness([Harness.connection("a"), Harness.connection("b")])
        let first = harness.start(on: "a")
        _ = try await harness.authority.window.question(0)
        let second = harness.start(on: "b")
        try await eventually("both wait") { (try? await harness.send(.status)) == .status(.pending(2)) }
        harness.directory.change("b") { $0.agentAccess = .off }
        try await harness.authority.approve(0)
        _ = try await first.value
        #expect(await failure { try await second.value }?.code == .connectionChanged)
        #expect(harness.authority.window.questions.count == 1)
    }

    // MARK: Expiry (APR-6)

    @Test func theBrokerExpiresRequestsByItself() async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: 0.15))
        #expect(await failure { try await harness.query() }?.code == .expired)
        try await eventually("the window is closed") { harness.authority.window.cancelledCount == 1 }
        try await harness.expectNothingRan(.denied(.expired))
    }

    /// Touch ID answers after the limit, from a window that did not close in time.
    @Test func anApprovalThatArrivesLateDoesNotRun() async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: 0.15))
        let answered = Recorder<Void>()
        harness.authority.window.answer { request in
            await Task { try? await Task.sleep(for: .milliseconds(400)) }.value
            answered.add(())
            return .approved(digest: request.digest)
        }
        #expect(await failure { try await harness.query() }?.code == .expired)
        #expect(answered.values.isEmpty)
        try await eventually("the late approval arrives") { !answered.values.isEmpty }
        try await eventually("nothing waits") { (try? await harness.send(.status)) == .status(.pending(0)) }
        try await harness.expectNothingRan(.denied(.expired))
    }

    @Test func requestsExpireWhileTheyWaitBehindOthers() async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: 0.3))
        // This window never closes, whatever it is told.
        let release = Mutex(false)
        harness.authority.window.answer { _ in
            await Task { try? await eventually("the test ends") { release.withLock { $0 } } }.value
            return .denied(.deniedByUser)
        }
        let queries = (0..<3).map { _ in harness.start() }
        for query in queries { #expect(await failure { try await query.value }?.code == .expired) }
        #expect(harness.authority.window.questions.count == 1)
        release.withLock { $0 = true }
        try await harness.expectNothingRan(.denied(.expired), .denied(.expired), .denied(.expired))
    }

    @Test(arguments: [Double.nan, .infinity, -5, 0, 1e300])
    func strangeTimeoutsInTheSettingsAreHarmless(_ timeout: TimeInterval) async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: timeout))
        harness.authority.approveAll()
        let error = await failure { try await harness.query() }
        #expect(error == nil || error?.code == .expired)
        #expect(harness.sessions.opened.count == (error == nil ? 1 : 0))
    }

    /// Introspection has no timeout of its own, so the broker is the one that stops it.
    @Test func introspectionHasATimeLimit() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onList {
            try await Task.sleep(for: .seconds(60))
            return []
        }
        let error = await failure { try await harness.send(.run(AgentJob(connection: "shop", operation: .schema(object: nil), timeout: .milliseconds(100)))) }
        #expect(error == AgentError(.timeout, "The statement was stopped after 100 milliseconds."))
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: "The time limit passed.")])
        #expect(await harness.sessions.opened[0].session.closeCount == 1)
    }

    /// What the driver says after it was told to stop is worth more than the fact that time ran out.
    @Test func deadlinesKeepTheVerdictOfTheDriver() async throws {
        await #expect(throws: DeadlineExceeded.self) { try await withDeadline(.milliseconds(50)) { try await Task.sleep(for: .seconds(60)) } }
        await #expect(throws: DBError.outcomeUnknown("lost")) {
            try await withDeadline(.milliseconds(50)) {
                do { try await Task.sleep(for: .seconds(60)) } catch { throw DBError.outcomeUnknown("lost") }
            }
        }
        #expect(try await withDeadline(.milliseconds(50)) {
            try? await Task.sleep(for: .seconds(60))
            return "finished just in time"
        } == "finished just in time")
    }

    // MARK: Queue (APR-7)

    @Test func requestsAreShownOneAtATimeAndInOrder() async throws {
        let harness = Harness()
        var queries: [Task<AgentResult, any Error>] = []
        for number in 0..<8 {
            queries.append(harness.start("SELECT \(number)"))
            try await eventually("\(number + 1) wait") { (try? await harness.send(.status)) == .status(.pending(number + 1)) }
        }
        for number in 0..<8 {
            _ = try await harness.authority.window.question(number)
            #expect(harness.authority.window.questions.count == number + 1)
            try await harness.authority.approve(number)
        }
        for query in queries { _ = try await query.value }
        #expect(harness.authority.window.mostOpen == 1)
        #expect(harness.authority.window.questions.map(\.operation) == (0..<8).map { .query(statement: "SELECT \($0)") })
    }

    @Test func aFullQueueRefusesMore() async throws {
        let harness = Harness(policy: AgentPolicy(maximumQueueLength: 2))
        let waiting = [harness.start(), harness.start()]
        try await eventually("two wait") { (try? await harness.send(.status)) == .status(.pending(2)) }
        #expect(await failure { try await harness.query() }?.code == .queueFull)
        try await harness.expectNothingRan(.denied(.queueFull))
        await harness.broker.denyPending(.deniedByUser)
        for query in waiting { #expect(await failure { try await query.value }?.code == .denied) }
        try await harness.expectNothingRan(.denied(.queueFull), .denied(.deniedByUser), .denied(.deniedByUser))
        #expect(harness.authority.window.questions.count == 1)
    }

    @Test func theAppFollowsHowManyWait() async throws {
        let harness = Harness()
        let counts = Recorder<Int>()
        let observer = Task { for await count in await harness.broker.pendingRequests() { counts.add(count) } }
        try await eventually("the first count arrives") { counts.values == [0] }
        let query = harness.start()
        try await eventually("one waits") { counts.values.last == 1 }
        query.cancel()
        try await eventually("none waits") { counts.values.last == 0 }
        observer.cancel()
        await observer.value
    }

    @Test func approvedStatementsRunAtTheSameTime() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let running = Recorder<Void>()
        harness.sessions.onExecute { _, _ in
            running.add(())
            try await eventually("both are running") { running.values.count == 2 }
            return []
        }
        async let first = harness.query(), second = harness.query()
        _ = try await (first, second)
    }
}

extension AgentStatus {
    static func pending(_ count: Int) -> AgentStatus { AgentStatus(version: AppIdentity.version, isLocked: false, isPaused: false, pendingRequests: count) }
}
