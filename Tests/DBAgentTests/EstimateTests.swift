import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// What a statement reads and costs, before anybody approves it and again when it runs (BQ-2, BQ-3).
struct EstimateTests {
    private static let gibibyte = QueryLimits.defaultBytesPerQuery

    private static func warehouse(access: AgentAccess = .readOnly, limit: Int64? = nil) -> ConnectionConfig {
        ConnectionConfig(name: "Warehouse", engine: .bigquery, alias: "warehouse", agentAccess: access, service: .bigQuery(BigQueryProject(project: "acme", dataset: "shop")),
                         limits: limit.map { QueryLimits(bytesPerQuery: $0) })
    }

    private static func estimate(_ scan: QueryEstimate.Scan = .atMost(3 << 20), cost: Decimal? = 0.02, payer: String = "acme", region: String = "US", kind: StatementKind = .read, type: String = "SELECT",
                                 warnings: [StatementWarning] = []) -> QueryEstimate {
        QueryEstimate(scan: scan, cost: cost.map { .init(amount: $0) }, billingProject: payer, region: region, kind: kind, statementType: type, warnings: warnings)
    }

    /// The answers of the service, one after the other. The last one stays.
    private func answers(_ estimates: QueryEstimate...) -> StubSessions.Estimate {
        let left = Mutex(estimates)
        return { _ in left.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
    }

    // MARK: Before the approval

    @Test func theUserSeesTheEstimateAndItIsPartOfTheApproval() async throws {
        let harness = Harness([Self.warehouse()]), steps = Recorder<AgentProgress>()
        harness.sessions.onEstimate(answers(Self.estimate(warnings: [StatementWarning(severity: .caution, message: "It reads a view.")])))
        async let reply = harness.query("SELECT id FROM shop.orders", on: "warehouse", onProgress: steps.add)
        let request = try await harness.authority.window.question()
        #expect(request.estimate == Self.estimate(warnings: [StatementWarning(severity: .caution, message: "It reads a view.")]))
        #expect(request.assessment.warnings.map(\.message).contains("It reads a view."))
        #expect(request.database == nil)
        // The trial has a session of its own, which is over.
        #expect(harness.sessions.opened.count == 1)
        #expect(await harness.sessions.opened[0].session.closeCount == 1)
        #expect(await harness.sessions.opened[0].session.executed.isEmpty)

        try await harness.authority.approve()
        _ = try await reply
        #expect(steps.values == [.estimating, .waitingForApproval, .connecting, .estimating, .running])
        #expect(harness.sessions.opened.map(\.purpose) == [.agent(readOnly: true), .agent(readOnly: true)])
        let second = harness.sessions.opened[1].session
        #expect(await second.estimated == ["SELECT id FROM shop.orders"])
        #expect(await second.executed.map(\.text) == ["SELECT id FROM shop.orders"])
        #expect(try await harness.outcome().usage?.estimate == request.estimate)
    }

    @Test func theDigestChangesWithWhatTheUserWasTold() {
        func digest(_ estimate: QueryEstimate?, _ guarantee: ReadOnlyGuarantee? = .unchecked) -> Data {
            let date = Date(timeIntervalSince1970: 0)
            return ApprovalRequest(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)), receivedAt: date, expiresAt: date, peer: StubInspector.peer,
                                   connection: Harness.connection().withID(of: Self.fixed), database: nil, operation: .query(statement: "SELECT 1"), access: .readOnly,
                                   assessment: StatementAssessment(kind: .read, statementCount: 1), reason: nil, rowLimit: 1, estimate: estimate, guarantee: guarantee).digest
        }
        let all = [digest(nil), digest(Self.estimate()), digest(Self.estimate(.atMost(4 << 20))), digest(Self.estimate(.atLeast(3 << 20))), digest(Self.estimate(cost: 0.03)), digest(Self.estimate(cost: nil)),
                   digest(Self.estimate(payer: "other")), digest(Self.estimate(region: "EU")), digest(nil, nil), digest(nil, .server(reason: "It does."))]
        #expect(Set(all).count == all.count)
        #expect(digest(Self.estimate()) == digest(Self.estimate()))
    }
    private static let fixed = Harness.connection()

    /// The others would have to log in for something that nobody approved.
    @Test(arguments: [Engine.postgres, .mysql, .mongodb]) func otherServicesAreNotAskedBeforeTheApproval(_ engine: Engine) async throws {
        let harness = Harness([Harness.connection(engine: engine)])
        let query = Task { try await harness.query(engine == .mongodb ? "db.a.find({})" : "SELECT 1") }
        let request = try await harness.authority.window.question()
        #expect(harness.sessions.opened.isEmpty && request.estimate == nil)
        harness.authority.window.answer(0, .denied(.deniedByUser))
        await #expect(throws: AgentError.self) { try await query.value }
        try await harness.expectNothingRan(.denied(.deniedByUser))
    }

    /// As when something between the broker and the driver does not know about estimates. The panel says that the cost is unknown.
    @Test func aSessionThatCannotTellIsStillAsked() async throws {
        let harness = Harness([Self.warehouse()])
        harness.authority.approveAll()
        harness.sessions.onEstimate(nil)
        _ = try await harness.query("SELECT 1", on: "warehouse")
        #expect(harness.authority.window.questions.map(\.estimate) == [nil])
        #expect(try await harness.outcome().usage == nil)
    }

    // MARK: Refused without asking

    @Test(arguments: [QueryEstimate.Scan.atMost(gibibyte + 1), .atLeast(5 * gibibyte)]) func moreThanTheLimitIsRefusedWithoutAsking(_ scan: QueryEstimate.Scan) async throws {
        let harness = Harness([Self.warehouse()])
        harness.sessions.onEstimate(answers(Self.estimate(scan)))
        let error = try #require(await failure { try await harness.query("SELECT 1", on: "warehouse") })
        #expect(error.code == .blockedByPolicy)
        #expect(error.reasons.first == (scan == .atLeast(5 * Self.gibibyte) ? "The limit is 1 GiB for each query, and it would read 5 GiB or more."
            : "The limit is 1 GiB for each query, and it would read a little more than that."))
        #expect(harness.authority.window.questions.isEmpty)
        let record = try await harness.outcome()
        #expect(record.outcome == .blocked(reasons: error.reasons))
        #expect(record.usage?.estimate?.scan == scan)
        #expect(await harness.sessions.opened.map(\.session)[0].executed.isEmpty)
    }

    @Test func theLimitIsTheOneOfTheConnection() async throws {
        let harness = Harness([Self.warehouse(limit: 10 * Self.gibibyte)])
        harness.authority.approveAll()
        harness.sessions.onEstimate(answers(Self.estimate(.atMost(10 * Self.gibibyte))))
        _ = try await harness.query("SELECT 1", on: "warehouse")
        #expect(harness.authority.window.questions.count == 1)
    }

    /// `DBPolicy` said that it reads, and BigQuery does not agree (BQ-4).
    @Test(arguments: [(StatementKind.write, "INSERT"), (.unknown, "SCRIPT"), (.administration, "EXPORT_DATA")]) func onlyWhatTheServiceCallsAReadIsARead(_ kind: StatementKind, _ type: String) async throws {
        let harness = Harness([Self.warehouse()])
        harness.sessions.onEstimate(answers(Self.estimate(kind: kind, type: type)))
        let error = try #require(await failure { try await harness.query("SELECT 1", on: "warehouse") })
        #expect(error.code == .blockedByPolicy && error.reasons == ["BigQuery calls it \(type.replacing("_", with: " "))."])
        #expect(harness.authority.window.questions.isEmpty)
    }

    @Test func withWriteAccessTheUserSeesTheWorstOfBothAnswers() async throws {
        let harness = Harness([Self.warehouse(access: .readWrite)])
        harness.authority.approveAll()
        harness.sessions.onEstimate(answers(Self.estimate(kind: .unknown, type: "CALL")))
        _ = try await harness.query("SELECT 1", on: "warehouse")
        #expect(harness.authority.window.questions.map(\.assessment.kind) == [.unknown])
        #expect(harness.authority.window.questions.map(\.guarantee) == [nil])
    }

    /// Before the approval, what the service says about the data is only for the log.
    @Test func anErrorOfTheServiceDoesNotTellNamesToTheRequester() async throws {
        let harness = Harness([Self.warehouse()])
        harness.sessions.onEstimate { _ in throw DBError.server(ServerError(message: "Unrecognized name: emial; Did you mean secret_email? at [1:8]", code: "invalidQuery", hint: "secret_hint", position: 7)) }
        let error = try #require(await failure { try await harness.query("SELECT emial FROM t", on: "warehouse") })
        #expect(error.code == .serverError && error.server?.code == "invalidQuery" && error.server?.position == 7)
        #expect(!"\(error)".contains("secret"))
        #expect(harness.authority.window.questions.isEmpty)
        let record = try await harness.outcome()
        guard case .failed(let message) = record.outcome else { throw NeverHappened(description: "It failed") }
        #expect(message.contains("secret_email") && !record.wasAnswered)
    }

    /// D7: the requester has to know which view it is, and the disk must not know the project of the connection.
    @Test func theLogDoesNotHaveTheProject() async throws {
        let harness = Harness([Self.warehouse()])
        for error in [DBError.unsupported("The statement was not run. The view “acme.shop.v” uses legacy SQL."), .syntax(message: "“acme.shop.v” is not a name.", position: 3)] {
            harness.sessions.onEstimate { _ in throw error }
            #expect("\(try #require(await failure { try await harness.query("SELECT 1", on: "warehouse") }))".contains("acme.shop.v"))
            guard case .blocked(let reasons) = try #require(harness.audit.records.last).outcome else { throw NeverHappened(description: "It was blocked") }
            #expect(reasons.count == 1 && reasons[0].contains("“<project>.shop.v”") && !reasons[0].contains("acme"))
        }
    }

    @Test func aMistakeInTheTextIsToldWhole() async throws {
        let harness = Harness([Self.warehouse()])
        harness.sessions.onEstimate { _ in throw DBError.server(ServerError(message: "Syntax error: Unexpected keyword FROM at [1:8]", code: "invalidQuery", position: 7)) }
        let error = try #require(await failure { try await harness.query("SELECT a FROM t", on: "warehouse") })
        #expect(error.code == .syntaxError && error.message == "Syntax error: Unexpected keyword FROM at [1:8]" && error.server?.position == 7)
    }

    @Test(arguments: [
        (DBError.unsupported("It calls a remote function."), AgentErrorCode.blockedByPolicy), (.authentication("bob@acme.com cannot log in"), .connectionFailed), (.timeout("slow"), .timeout),
        (.connection("api.example.com is not there"), .connectionFailed), (.protocolViolation("?"), .connectionFailed),
    ])
    func failuresOfTheTrialEndTheRequest(_ failure: DBError, _ code: AgentErrorCode) async throws {
        let harness = Harness([Self.warehouse()])
        harness.sessions.onEstimate { _ in throw failure }
        let error = try #require(await DBAgentTests.failure { try await harness.query("SELECT 1", on: "warehouse") })
        #expect(error.code == code)
        #expect(!"\(error)".contains("acme.com") && !"\(error)".contains("example.com"))
        #expect(harness.authority.window.questions.isEmpty)
        #expect(await harness.sessions.opened[0].session.closeCount == 1)
    }

    /// Nobody has to approve a trial, so a process could send as many as it wants.
    @Test func trialsHaveALimitOfTheirOwn() async throws {
        let harness = Harness([Self.warehouse()], limits: AgentServer.Limits(clients: 20, clientsPerProcess: 20)), isOpen = Mutex(false), asked = Mutex(0)
        harness.sessions.onEstimate { _ in
            asked.withLock { $0 += 1 }
            try await eventually("the service answers") { isOpen.withLock { $0 } }
            return Self.estimate()
        }
        let first = (0..<4).map { _ in harness.start("SELECT 1", on: "warehouse") }
        try await eventually("four are asked") { asked.withLock { $0 } == 4 }
        #expect(await failure { try await harness.query("SELECT 1", on: "warehouse") }?.code == .queueFull)
        #expect(asked.withLock { $0 } == 4)
        harness.authority.approveAll()
        isOpen.withLock { $0 = true }
        for query in first { _ = try await query.value }
    }

    @Test func aRequesterThatLeavesEndsItsTrial() async throws {
        let harness = Harness([Self.warehouse()]), asked = Mutex(false), wasCancelled = Mutex(false)
        harness.sessions.onEstimate { _ in
            asked.withLock { $0 = true }
            do { try await Task.sleep(for: .seconds(20)) } catch { wasCancelled.withLock { $0 = true } }
            throw DBError.cancelled
        }
        let query = harness.start("SELECT 1", on: "warehouse")
        try await eventually("the service is asked") { asked.withLock { $0 } }
        query.cancel()
        #expect(try await harness.outcome().outcome == .denied(.requesterDisconnected))
        #expect(wasCancelled.withLock { $0 } && harness.authority.window.questions.isEmpty)
    }

    // MARK: When it runs

    @Test(arguments: [
        estimate(.atMost(4 << 30)), estimate(.atLeast(3 << 20)), estimate(.unknown), estimate(cost: nil), estimate(cost: 0.04), estimate(payer: "other"), estimate(region: "EU"), estimate(kind: .write, type: "MERGE"),
        estimate(warnings: [StatementWarning(severity: .caution, message: "It reads data that is not in BigQuery.")]),
    ])
    func whatTheUserWasToldIsCheckedAgain(_ later: QueryEstimate) async throws {
        let harness = Harness([Self.warehouse(access: .readWrite, limit: 100 * Self.gibibyte)])
        harness.authority.approveAll()
        harness.sessions.onEstimate(answers(Self.estimate(), later))
        #expect(await failure { try await harness.query("SELECT 1", on: "warehouse") }?.code == .termsChanged)
        let record = try await harness.outcome()
        #expect(record.outcome == .denied(.termsChanged) && record.wasAnswered && record.usage?.estimate == later)
        #expect(await harness.sessions.opened[1].session.executed.isEmpty)
        #expect(await harness.sessions.opened[1].session.closeCount == 1)
    }

    /// A table that grew while the request waited.
    @Test(arguments: [estimate(.atMost(1)), estimate(.atMost((3 << 20) + 5_000)), estimate(cost: 0.03), estimate(warnings: [StatementWarning(severity: .info, message: "News.")])])
    func aboutTheSameIsTheSame(_ later: QueryEstimate) async throws {
        let harness = Harness([Self.warehouse()])
        harness.authority.approveAll()
        harness.sessions.onEstimate(answers(Self.estimate(), later))
        _ = try await harness.query("SELECT 1", on: "warehouse")
        #expect(try await harness.outcome().outcome == .succeeded(rows: 1))
    }

    /// By then the user approved it, so the requester gets the whole answer.
    @Test func afterTheApprovalTheErrorIsWhole() async throws {
        let harness = Harness([Self.warehouse()]), isSecond = Mutex(false)
        harness.authority.approveAll()
        harness.sessions.onEstimate { _ in
            guard isSecond.withLock({ defer { $0 = true }; return $0 }) else { return Self.estimate() }
            throw DBError.server(ServerError(message: "Not found: Table acme:shop.orders", code: "notFound"))
        }
        let error = await failure { try await harness.query("SELECT 1", on: "warehouse") }
        #expect(error?.code == .serverError && error?.message == "Not found: Table acme:shop.orders")
    }

    // MARK: Who stops changes (D14)

    @Test func theGuaranteeIsOnlyOfTheServerAfterASessionSaidIt() async throws {
        let harness = Harness([Harness.connection(), Harness.connection("other", access: .readWrite)]), server = ReadOnlyGuarantee.server(reason: "The server refuses changes.")
        harness.authority.approveAll()
        harness.sessions.set(guarantee: server)
        for _ in 0..<2 { _ = try await harness.query() }
        #expect(harness.authority.window.questions.map(\.guarantee) == [.unchecked, server])
        _ = try await harness.query(on: "other")
        #expect(harness.authority.window.questions.last?.guarantee == nil)

        // Of another login, nobody knows it.
        harness.directory.change("shop") { $0.username = "ada" }
        _ = try await harness.query()
        #expect(harness.authority.window.questions.last?.guarantee == .unchecked)
    }

    @Test func aServerThatDoesNotGuaranteeItAnyMoreRunsNothing() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.set(guarantee: .server(reason: "The server refuses changes."))
        _ = try await harness.query()
        harness.sessions.set(guarantee: .app(reason: "The user can write now."))
        #expect(await failure { try await harness.query() }?.code == .termsChanged)
        #expect(await harness.sessions.opened[1].session.executed.isEmpty)
        // The next request says the truth, and then it runs.
        _ = try await harness.query()
        #expect(harness.authority.window.questions.last?.guarantee == .app(reason: "The user can write now."))
    }

    /// The trial already has a session, so the first request knows it too.
    @Test func theTrialAlsoSaysWhoStopsChanges() async throws {
        let harness = Harness([Self.warehouse()])
        harness.authority.approveAll()
        harness.sessions.set(guarantee: .server(reason: "BigQuery refuses changes."))
        _ = try await harness.query("SELECT 1", on: "warehouse")
        #expect(harness.authority.window.questions.map(\.guarantee) == [.server(reason: "BigQuery refuses changes.")])
    }
}
