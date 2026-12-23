import DBCore
import Foundation
import Testing
@testable import DBAgent

/// Requests that must not reach the database. Each test also checks that no session was opened and that the log has one entry.
struct RefusalTests {
    // MARK: Without asking the user

    @Test func pausedAccessRefusesEverythingButStatus() async throws {
        let harness = Harness(policy: AgentPolicy(isPaused: true), isLocked: true)
        #expect(await failure { try await harness.query() }?.code == .agentAccessPaused)
        #expect(await failure { try await harness.send(.connections) }?.code == .agentAccessPaused)
        #expect(try await harness.send(.status) == .status(AgentStatus(version: AppIdentity.version, isLocked: true, isPaused: true, pendingRequests: 0)))
        #expect(harness.lock.window.questions.isEmpty && harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.denied(.agentAccessPaused))
        #expect(harness.audit.records.map(\.wasAnswered) == [false])
    }

    /// CON-9: an agent may take a connection string for a name. Its password must not reach the log, nor the terminal.
    @Test(arguments: [
        "app:hunter2@db.example.com/shop", "postgres://app:hunter2@db.example.com/shop", "host=db user=app password = hunter2", "Server=db;Password=hunter2",
        #"{"password":"hunter2"}"#, "hunter2@db", "app:hun\u{200B}ter2@db",
    ])
    func aConnectionStringIsNotAName(_ text: String) async throws {
        let harness = Harness()
        let error = try #require(await failure { try await harness.query(on: text) })
        #expect(error.code == .connectionNotFound)
        #expect(error.message.hasPrefix("No connection with that name is available to agents. “\(AppIdentity.cliName) connections” lists"))
        #expect(harness.audit.records.map(\.connectionName) == ["Unknown connection"])
        try await harness.expectNothingRan(.blocked(reasons: [error.message]))

        // Nor when nobody looks for the connection.
        harness.policies.change { $0.isPaused = true }
        _ = await failure { try await harness.query(on: text) }
        #expect(harness.audit.records.map(\.connectionName) == ["Unknown connection", "Unknown connection"])
    }

    @Test(arguments: ["shop-2", "Tienda nº 5 (Perú)", "日本 v1.2_b", "Cafe\u{301}"])
    func aNameThatDoesNotExistIsInTheLog(_ name: String) async throws {
        let harness = Harness()
        #expect(await failure { try await harness.query(on: name) }?.message.hasPrefix("No connection named “\(name)” is") == true)
        #expect(harness.audit.records.map(\.connectionName) == [name])
    }

    /// An agent must not find out which connections exist without agent access.
    @Test func accessOffLooksLikeAConnectionThatDoesNotExist() async throws {
        let harness = Harness([Harness.connection("known", access: .off), Harness.connection("other")])
        let off = try #require(await failure { try await harness.query(on: "known") })
        let offByName = try #require(await failure { try await harness.query(on: "Shop known") })
        let missing = try #require(await failure { try await harness.query(on: "never") })
        #expect(off.code == .connectionNotFound)
        #expect(off.message == missing.message.replacing("never", with: "known"))
        #expect(offByName.message == missing.message.replacing("never", with: "Shop known"))
        #expect(off.message.contains("turn on its agent access"))
        #expect(harness.authority.window.questions.isEmpty)
        #expect(harness.audit.records.allSatisfy { $0.connectionID == nil })
        try await harness.expectNothingRan(.blocked(reasons: [off.message]), .blocked(reasons: [offByName.message]), .blocked(reasons: [missing.message]))
    }

    @Test func sharedNamesNeedTheAlias() async throws {
        var first = Harness.connection("one"), second = Harness.connection("two"), hidden = Harness.connection("three", access: .off)
        first.name = "Main"
        second.name = "main"
        hidden.name = "MAIN"
        let harness = Harness([second, first, hidden])
        let error = try #require(await failure { try await harness.query(on: "main") })
        #expect(error.code == .connectionNotFound)
        #expect(error.message.hasSuffix("Use the alias: one, two."))
        try await harness.expectNothingRan(.blocked(reasons: [error.message]))
    }

    /// The user is not asked to approve a text that can never run, and the agent learns what to correct.
    @Test(arguments: [(Engine.redis, "GET \"abc", 4), (.memcached, "get \"a", 4), (.mongodb, "db.users.find({a: 1}", 20)], [AgentAccess.readOnly, .readWrite])
    func aMistakeInTheTextIsNotAQuestion(statement: (engine: Engine, text: String, position: Int), access: AgentAccess) async throws {
        let harness = Harness([Harness.connection(engine: statement.engine, access: access)])
        harness.authority.approveAll()
        let error = try #require(await failure { try await harness.query(statement.text) })
        #expect(error.code == .syntaxError && error.code.exitCode == 1)
        #expect(error.server?.position == statement.position && error.server?.message == error.message)
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: [error.message]))
        #expect(harness.audit.records.map(\.wasAnswered) == [false])
    }

    /// D4
    @Test(arguments: [
        (Engine.postgres, "DELETE FROM t"), (.postgres, "SELECT 1; SELECT 2"), (.mysql, "SELECT 1 INTO OUTFILE '/tmp/x'"), (.redis, "SET a 1"),
        (.memcached, "delete a"), (.mongodb, "db.t.deleteMany({})"), (.postgres, "gibberish"),
    ])
    func readOnlyViolationsNeverReachTheUser(engine: Engine, statement: String) async throws {
        let harness = Harness([Harness.connection(engine: engine)])
        harness.authority.approveAll()
        let error = try #require(await failure { try await harness.query(statement) })
        #expect(error.code == .blockedByPolicy)
        #expect(!error.reasons.isEmpty)
        #expect(harness.authority.window.questions.isEmpty)
        #expect(harness.audit.records.first?.connectionName == "Shop shop")
        #expect(harness.audit.records.first?.wasAnswered == false)
        try await harness.expectNothingRan(.blocked(reasons: error.reasons))
    }

    @Test(arguments: [
        AgentJob(connection: "shop", operation: .query(statement: " \n\t ")),
        AgentJob(connection: "shop", operation: .query(statement: "-- nothing here")),
        AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"), rowLimit: 0),
        AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"), rowLimit: Int.min),
        AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"), timeout: .zero),
        AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"), database: ""),
        AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"), database: "prod\u{202E}tset"),
        AgentJob(connection: "shop", operation: .schema(object: "a\u{200B}b")),
        AgentJob(connection: "shop", operation: .schema(object: String(repeating: "a", count: 10_000))),
    ])
    func impossibleRequestsNeverReachTheUser(_ job: AgentJob) async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        let error = try #require(await failure { try await harness.send(.run(job)) })
        #expect(error.code == .malformedRequest)
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: [error.message]))
    }

    @Test(arguments: [
        (Engine.redis, AgentJob(connection: "shop", operation: .schema(object: nil))),
        (.memcached, AgentJob(connection: "shop", operation: .schema(object: "key"))),
        (.memcached, AgentJob(connection: "shop", operation: .query(statement: "get a"), database: "1")),
    ])
    func whatTheEngineDoesNotHaveIsRefused(engine: Engine, job: AgentJob) async throws {
        let harness = Harness([Harness.connection(engine: engine)])
        let error = try #require(await failure { try await harness.send(.run(job)) })
        #expect(error.code == .unsupported)
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: [error.message]))
    }

    @Test func unreadableConnectionsAreAnError() async throws {
        let harness = Harness()
        harness.directory.set(.failure(.connection(Harness.secret)))
        let error = try #require(await failure { try await harness.query() })
        #expect(error.code == .internalError)
        #expect(!error.message.contains(Harness.secret))
        try await harness.expectNothingRan(.failed(message: error.message))
        #expect(harness.audit.records.map(\.wasAnswered) == [false])
    }

    /// SEC-3: whoever keeps the log must be able to tell what the user decided from what costs nothing to repeat.
    @Test func whatTheUserDidNotAnswerIsMarked() async throws {
        let harness = Harness(policy: AgentPolicy(approvalTimeout: 20, maximumQueueLength: 1))
        let first = harness.start()
        _ = try await harness.authority.window.question()
        #expect(await failure { try await harness.query() }?.code == .queueFull)
        harness.authority.window.answer(0, .denied(.deniedByUser))
        #expect(await failure { try await first.value }?.code == .denied)
        harness.policies.change { $0.approvalTimeout = 0.05 }
        #expect(await failure { try await harness.query() }?.code == .expired)
        #expect(harness.audit.records.map(\.outcome) == [.denied(.queueFull), .denied(.deniedByUser), .denied(.expired)])
        #expect(harness.audit.records.map(\.wasAnswered) == [false, true, false])

        // Approved, and then something changed before it ran.
        harness.policies.change { $0.approvalTimeout = 20 }
        harness.authority.window.answer { [policies = harness.policies] in
            policies.change { $0.isPaused = true }
            return .approved(digest: $0.digest)
        }
        #expect(await failure { try await harness.query() }?.code == .agentAccessPaused)
        #expect(harness.audit.records.last?.wasAnswered == true)
        #expect(harness.sessions.opened.isEmpty)
    }

    // MARK: By the user

    @Test(arguments: [
        (DenialReason.deniedByUser, AgentErrorCode.denied), (.expired, .expired), (.authenticationUnavailable, .authenticationUnavailable),
        (.appLocked, .appLocked),
    ])
    func denialsStopTheRequest(_ reason: DenialReason, code: AgentErrorCode) async throws {
        let harness = Harness()
        harness.authority.window.answer { _ in .denied(reason) }
        #expect(await failure { try await harness.query() }?.code == code)
        try await harness.expectNothingRan(.denied(reason))
        #expect(harness.audit.records.map(\.wasAnswered) == [reason == .deniedByUser])
    }

    /// An approval is bound to one request, even when the next one is identical (APR-8).
    @Test func anApprovalWorksOnlyForItsRequest() async throws {
        let harness = Harness()
        let first = harness.start()
        let digest = try await harness.authority.window.question(0).digest
        harness.authority.window.answer(0, .denied(.deniedByUser))
        _ = await first.result

        let second = harness.start()
        _ = try await harness.authority.window.question(1)
        harness.authority.window.answer(1, .approved(digest: digest))
        #expect(await failure { try await second.value }?.code == .approvalMismatch)
        try await harness.expectNothingRan(.denied(.deniedByUser), .denied(.approvalMismatch))
    }

    @Test func aUsedApprovalCannotBeRepeated() async throws {
        let harness = Harness()
        let used = Recorder<Data>()
        harness.authority.window.answer { request in
            if used.values.isEmpty { used.add(request.digest) }
            return .approved(digest: used.values[0])
        }
        _ = try await harness.query()
        #expect(await failure { try await harness.query() }?.code == .approvalMismatch)
        #expect(harness.sessions.opened.count == 1)
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 1), .denied(.approvalMismatch)])
    }

    @Test(arguments: [Data(), Data(repeating: 0, count: 32)])
    func anEmptyApprovalIsNotAnApproval(_ digest: Data) async throws {
        let harness = Harness()
        harness.authority.window.answer { _ in .approved(digest: digest) }
        #expect(await failure { try await harness.query() }?.code == .approvalMismatch)
        try await harness.expectNothingRan(.denied(.approvalMismatch))
    }

    // MARK: Text of the requester

    @Test func theReasonIsCleanedBeforeItIsShownOrStored() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        _ = try await harness.query(reason: "  Fix\u{202E}\u{200B} bug\u{1B}[31m\r\n42  ")
        _ = try await harness.query(reason: String(repeating: "w", count: 500_000))
        _ = try await harness.query(reason: "a" + String(repeating: "\u{0301}", count: 1_000))
        _ = try await harness.query(reason: " \u{200B}\n")
        let reasons = harness.authority.window.questions.map(\.reason)
        #expect(reasons[0] == "Fix bug [31m 42")
        #expect(reasons[1]?.unicodeScalars.count == 501)
        #expect(reasons[1]?.hasSuffix("…") == true)
        #expect(reasons[2]?.unicodeScalars.count == 4)
        #expect(reasons[3] == nil)
        #expect(harness.audit.records.map(\.reason) == reasons)
    }

    @Test func aHostileConnectionNameIsShownClean() async throws {
        let harness = Harness()
        for name in ["x\u{202E}\u{1B}]0;" + String(repeating: "y", count: 100_000), "x\u{202E}\u{1B} \n y", String(repeating: "y", count: 100_000), "\u{200B}"] {
            let error = try #require(await failure { try await harness.query(on: name) })
            #expect(error.code == .connectionNotFound)
            #expect(error.message.count < 500)
            #expect(!UntrustedText.hasHiddenCharacters(error.message))
        }
        #expect(harness.audit.records.map(\.connectionName) == ["Unknown connection", "x y", "Unknown connection", "Unknown connection"])
    }

    /// CON-9
    @Test func noDescriptionHasThePassword() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        _ = try await harness.query()
        let request = try #require(harness.authority.window.questions.only)
        var dumped = ""
        dump(request, to: &dumped)
        dump(harness.audit.records, to: &dumped)
        #expect(!"\(request) \(String(reflecting: request)) \(harness.audit.records) \(dumped)".contains(Harness.secret))
    }
}
