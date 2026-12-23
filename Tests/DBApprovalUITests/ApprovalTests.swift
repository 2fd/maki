import DBAgent
import DBCore
import Foundation
import Testing
@testable import DBApprovalUI

@MainActor
final class FakePresenter: ApprovalPresenter {
    private(set) var shown: [ApprovalModel] = []
    private(set) var current: ApprovalModel?
    private(set) var dismissals = 0
    /// Whether the user sees a panel as soon as it opens.
    var isScreenOn = true
    /// Whether the app is active and the panel has the keyboard.
    var isInFront = true

    func present(_ model: ApprovalModel) {
        shown.append(model)
        current = model
        model.flow.frontChanged(isInFront)
        if isScreenOn { model.visibilityChanged(true) }
    }
    func dismiss() {
        current = nil
        dismissals += 1
    }
}

@MainActor
struct ApprovalHarness {
    let clock = FakeClock()
    let device = FakeDevice()
    let presenter = FakePresenter()
    let authenticator: BiometricAuthenticator
    let coordinator: ApprovalCoordinator

    init(allowsPassword: Bool = true) {
        authenticator = device.authenticator()
        coordinator = ApprovalCoordinator(authenticator: authenticator, policies: StubPolicies(AgentPolicy(allowsPasswordFallback: allowsPassword)),
                                          time: clock.time, presenter: presenter)
    }

    func request(_ statement: String = "SELECT 1", limit: TimeInterval = 120) -> ApprovalRequest {
        makeRequest(.query(statement: statement), now: clock.now, limit: limit)
    }

    /// Sends it and waits until it is on screen, or in the queue.
    func ask(_ request: ApprovalRequest) async -> Task<ApprovalDecision, Never> {
        let task = Task { await coordinator.requestApproval(for: request) }
        await settle()
        return task
    }
}

/// The path of a request from the broker to the answer (APR-5…APR-8).
@MainActor
struct ApprovalTests {
    @Test func aFingerApprovesExactlyWhatWasShown() async throws {
        let harness = ApprovalHarness()
        let request = harness.request("SELECT * FROM orders")
        let answer = await harness.ask(request)
        #expect(harness.presenter.shown.map(\.content.subject) == [.statement("SELECT * FROM orders")])
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest))
        #expect(harness.presenter.current == nil)
        #expect(harness.device.methods == [.biometrics])
    }

    @Test func theSensorIsOffDuringThePauseOfEachRequest() async throws {
        let harness = ApprovalHarness()
        let first = await harness.ask(harness.request("SELECT 1")), second = await harness.ask(harness.request("SELECT 2"))
        for answer in [first, second] {
            #expect(!harness.device.isSensorOn)
            await harness.clock.advance(.milliseconds(599))
            #expect(!harness.device.isSensorOn)
            await harness.clock.advance(.milliseconds(1))
            #expect(harness.device.isSensorOn)
            try harness.device.answer(.succeeded)
            _ = await answer.value
            await settle()
        }
        // One question of macOS per request, each with a context of its own.
        #expect(harness.device.methods == [.biometrics, .biometrics])
    }

    @Test func requestsAreShownOneByOneInOrder() async throws {
        let harness = ApprovalHarness()
        var answers: [Task<ApprovalDecision, Never>] = []
        for number in 1...3 { answers.append(await harness.ask(harness.request("SELECT \(number)"))) }
        #expect(harness.presenter.shown.count == 1)
        #expect(harness.presenter.current?.waitingCount == 2)
        for (index, answer) in answers.enumerated() {
            #expect(harness.presenter.current?.content.subject == .statement("SELECT \(index + 1)"))
            harness.presenter.current?.deny()
            #expect(await answer.value == .denied(.deniedByUser))
        }
        #expect(harness.presenter.current == nil)
    }

    @Test func denyingTurnsTheSensorOff() async {
        let harness = ApprovalHarness()
        let answer = await harness.ask(harness.request())
        await harness.clock.advance(.seconds(1))
        #expect(harness.device.isSensorOn)
        let model = harness.presenter.current
        model?.deny()
        #expect(!harness.device.isSensorOn)
        // Keys and clicks that come late change nothing.
        model?.deny()
        model?.denyAll()
        #expect(await answer.value == .denied(.deniedByUser))
        #expect(harness.presenter.dismissals == 1)
        #expect(harness.device.contexts.allSatisfy { $0.method == nil || $0.isInvalidated })
    }

    @Test func theRequestExpires() async {
        let harness = ApprovalHarness()
        let answer = await harness.ask(harness.request(limit: 30))
        #expect(harness.presenter.current?.secondsLeft == 30)
        await harness.clock.advance(.seconds(29.5))
        #expect(harness.presenter.current?.secondsLeft == 1)
        #expect(harness.device.isSensorOn)
        await harness.clock.advance(.seconds(1))
        #expect(await answer.value == .denied(.expired))
        #expect(!harness.device.isSensorOn)
        #expect(harness.presenter.current == nil)
    }

    @Test func aRequestThatExpiredInTheQueueIsNotShown() async {
        let harness = ApprovalHarness()
        let first = await harness.ask(harness.request(limit: 300)), second = await harness.ask(harness.request(limit: 60))
        await harness.clock.advance(.seconds(61))
        harness.presenter.current?.deny()
        #expect(await first.value == .denied(.deniedByUser))
        #expect(await second.value == .denied(.expired))
        #expect(harness.presenter.shown.count == 1)
    }

    /// The Mac slept: the clock jumped, and no timer ran yet.
    @Test func aFingerAfterTheEndDoesNotApprove() {
        let request = makeRequest(now: Date(timeIntervalSince1970: 0), limit: 60)
        var machine = ApprovalMachine(request)
        machine.handle(.timePassed, at: Date(timeIntervalSince1970: 59))
        #expect(machine.decision == nil)
        machine.handle(.authenticated, at: Date(timeIntervalSince1970: 60))
        #expect(machine.decision == .denied(.expired))
    }

    @Test func theFirstAnswerCounts() {
        let request = makeRequest(), now = Date()
        let events: [(ApprovalMachine.Event, ApprovalDecision)] = [
            (.authenticated, .approved(digest: request.digest)), (.deniedByUser, .denied(.deniedByUser)),
            (.withdrawn, .denied(.requesterDisconnected)), (.authenticationUnavailable, .denied(.authenticationUnavailable)),
        ]
        for (first, decision) in events {
            var machine = ApprovalMachine(request)
            machine.handle(first, at: now)
            for (later, _) in events { machine.handle(later, at: now) }
            machine.handle(.timePassed, at: now.addingTimeInterval(1_000))
            #expect(machine.decision == decision)
        }
    }

    @Test func aRequesterThatLeavesClosesThePanel() async {
        let harness = ApprovalHarness()
        let answer = await harness.ask(harness.request()), other = await harness.ask(harness.request("SELECT 2"))
        await harness.clock.advance(.seconds(1))
        answer.cancel()
        #expect(await answer.value == .denied(.requesterDisconnected))
        await settle()
        #expect(harness.presenter.current?.content.subject == .statement("SELECT 2"))
        #expect(!harness.device.isSensorOn)
        other.cancel()
        #expect(await other.value == .denied(.requesterDisconnected))
        #expect(harness.presenter.current == nil)
    }

    @Test func aRequesterThatLeavesTheQueueIsNeverShown() async {
        let harness = ApprovalHarness()
        let first = await harness.ask(harness.request()), second = await harness.ask(harness.request("SELECT 2"))
        second.cancel()
        #expect(await second.value == .denied(.requesterDisconnected))
        #expect(harness.presenter.current?.waitingCount == 0)
        harness.presenter.current?.deny()
        _ = await first.value
        #expect(harness.presenter.shown.count == 1)
    }

    @Test func aRequestCancelledBeforeItArrivesIsNotShown() async {
        let harness = ApprovalHarness()
        let request = harness.request()
        let task = Task { () -> ApprovalDecision in
            withUnsafeCurrentTask { $0?.cancel() }
            return await harness.coordinator.requestApproval(for: request)
        }
        #expect(await task.value == .denied(.requesterDisconnected))
        #expect(harness.presenter.shown.isEmpty)
    }

    @Test func theSensorNeedsAVisiblePanel() async {
        let harness = ApprovalHarness()
        harness.presenter.isScreenOn = false
        let answer = await harness.ask(harness.request())
        await harness.clock.advance(.seconds(5))
        #expect(harness.device.methods.isEmpty)
        harness.presenter.current?.visibilityChanged(true)
        await harness.clock.advance(.milliseconds(600))
        #expect(harness.device.isSensorOn)
        // The screen is locked: the finger that unlocks it must not approve.
        harness.presenter.current?.visibilityChanged(false)
        #expect(!harness.device.isSensorOn)
        answer.cancel()
        _ = await answer.value
    }

    // MARK: A request that takes the place of another one

    /// The requester decides when its request goes away, for example when the finger for it is on its way.
    @Test(arguments: [true, false])
    func aFingerForAWithdrawnRequestDoesNotApproveTheNextOne(_ isWaiting: Bool) async throws {
        let harness = ApprovalHarness()
        let harmless = await harness.ask(harness.request("SELECT count(*) FROM orders"))
        let request = harness.request("DELETE FROM orders")
        var replacement = isWaiting ? await harness.ask(request) : nil
        await harness.clock.advance(.seconds(3))
        #expect(harness.device.isSensorOn && harness.presenter.current?.isReplacement == false)
        harmless.cancel()
        _ = await harmless.value
        await settle()
        // The broker only sends the next one after the answer to this one.
        if replacement == nil { replacement = await harness.ask(request) }
        let model = try #require(harness.presenter.current)
        #expect(model.content.subject == .statement("DELETE FROM orders") && model.isReplacement)
        #expect(model.announcement.hasPrefix(ApprovalModel.replacementNote))
        await harness.clock.advance(.milliseconds(1_990))
        #expect(!harness.device.isSensorOn)
        await harness.clock.advance(.milliseconds(10))
        #expect(harness.device.isSensorOn)
        // A finger that did not match gets the normal pause.
        try harness.device.answer(.rejected)
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
        #expect(await replacement?.value == .approved(digest: request.digest))
    }

    @Test func anExpiredRequestIsNotReplacedInSilence() async {
        let harness = ApprovalHarness()
        let first = await harness.ask(harness.request(limit: 30)), second = await harness.ask(harness.request("SELECT 2"))
        await harness.clock.advance(.seconds(31))
        #expect(await first.value == .denied(.expired))
        #expect(harness.presenter.current?.isReplacement == true)
        second.cancel()
        _ = await second.value
    }

    @Test func afterAnAnswerTheNextRequestIsAnOrdinaryOne() async throws {
        let harness = ApprovalHarness()
        let answers = [await harness.ask(harness.request("SELECT 1")), await harness.ask(harness.request("SELECT 2")), await harness.ask(harness.request("SELECT 3"))]
        harness.presenter.current?.deny()
        #expect(harness.presenter.current?.isReplacement == false)
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
        await settle()
        #expect(harness.presenter.current?.isReplacement == false)
        // The panel was closed for some time, so nobody can take the new request for the old one.
        answers[2].cancel()
        _ = await answers[2].value
        await harness.clock.advance(.seconds(11))
        let later = await harness.ask(harness.request("SELECT 4"))
        #expect(harness.presenter.current?.isReplacement == false)
        later.cancel()
        _ = await later.value
    }

    /// The broker takes back the request on screen too, but it was the user who refused it.
    @Test func denyAllIsAnAnswer() async {
        let harness = ApprovalHarness(), broker = FakePending()
        harness.coordinator.connect(to: broker)
        let answer = await harness.ask(harness.request())
        await broker.onDeny {
            answer.cancel()
            _ = await answer.value
        }
        harness.presenter.current?.denyAll()
        _ = await answer.value
        await settle()
        let next = await harness.ask(harness.request("SELECT 2"))
        #expect(harness.presenter.current?.content.subject == .statement("SELECT 2") && harness.presenter.current?.isReplacement == false)
        next.cancel()
        _ = await next.value
    }

    // MARK: Behind another app

    /// macOS stops the sensor of a window unless the app is active, and then nothing would ever answer.
    @Test func behindAnotherAppMacOSAsksInItsDialog() async throws {
        let harness = ApprovalHarness()
        harness.presenter.isInFront = false
        let request = harness.request()
        let answer = await harness.ask(request)
        await harness.clock.advance(.milliseconds(600))
        #expect(harness.device.isInDialog && harness.device.methods == [.biometrics])
        #expect(harness.presenter.current?.flow.hasDialog == true)
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest))
    }

    @Test func comingToTheFrontBringsTheSensorToTheWindow() async throws {
        let harness = ApprovalHarness()
        harness.presenter.isInFront = false
        let request = harness.request()
        let answer = await harness.ask(request)
        await harness.clock.advance(.milliseconds(600))
        let flow = try #require(harness.presenter.current?.flow)
        flow.frontChanged(true)
        // The dialog closes, and the finger that was on it does not count here.
        #expect(!harness.device.isSensorOn)
        await harness.clock.advance(.milliseconds(600))
        #expect(harness.device.isSensorOn && !harness.device.isInDialog && !flow.hasDialog)
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest))
    }

    @Test func theDialogDoesNotFollowTheUserToAnotherApp() async throws {
        let harness = ApprovalHarness()
        let answer = await harness.ask(harness.request())
        await harness.clock.advance(.milliseconds(600))
        let flow = try #require(harness.presenter.current?.flow)
        var requests = 0
        flow.comeToFront = { requests += 1 }
        flow.frontChanged(false)
        await harness.clock.advance(.seconds(5))
        #expect(!harness.device.isSensorOn && flow.phase == .away)
        // The button works even if macOS does not bring the app to the front.
        flow.useSensor()
        await harness.clock.advance(.milliseconds(600))
        #expect(requests == 1 && harness.device.isInDialog)
        // Closing the dialog is not an answer, and it stays closed.
        try harness.device.answer(.cancelled)
        await harness.clock.advance(.seconds(5))
        #expect(!harness.device.isSensorOn && flow.phase == .away && harness.presenter.current?.decision == nil)
        harness.presenter.current?.deny()
        #expect(await answer.value == .denied(.deniedByUser))
    }

    @Test func aLongStatementIsReadyBeforeTheSensor() async throws {
        let harness = ApprovalHarness()
        let text = (1...3_000).map { "SELECT \($0) AS number_\($0);" }.joined(separator: "\n")
        let request = harness.request(text)
        let answer = await harness.ask(request)
        let model = try #require(harness.presenter.current)
        if model.statement == nil { #expect(model.flow.phase == .hidden) }
        try await eventually("the statement is ready") { model.statement != nil }
        #expect(model.longStatementNote == "Long statement: \(3_000.formatted()) lines, \(text.count.formatted()) characters. Read all of it first.")
        #expect(!harness.device.isSensorOn)
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest))
    }

    // MARK: Password

    @Test func thePasswordReplacesAMissingSensor() async throws {
        let harness = ApprovalHarness()
        harness.device.problem = .notAvailable
        let request = harness.request()
        let answer = await harness.ask(request)
        await harness.clock.advance(.seconds(3))
        #expect(harness.device.methods.isEmpty)
        harness.presenter.current?.usePassword()
        await settle()
        #expect(harness.device.methods == [.password])
        #expect(harness.device.asking.first?.reason == "run a query on “Shop” (shop) for claude")
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest))
    }

    @Test func withoutPasswordNorSensorItIsDeniedAndExplained() async {
        let harness = ApprovalHarness(allowsPassword: false)
        harness.device.problem = .notAvailable
        let answer = await harness.ask(harness.request())
        #expect(await answer.value == .denied(.authenticationUnavailable))
        // The requester has its answer, and the panel goes on saying why.
        let notice = harness.presenter.current
        #expect(notice?.unavailableProblem == .notAvailable)
        notice?.usePassword()
        #expect(harness.device.methods.isEmpty)
        notice?.deny()
        #expect(harness.presenter.current == nil)
    }

    @Test func theNextRequestReplacesTheNotice() async {
        let harness = ApprovalHarness(allowsPassword: false)
        harness.device.problem = .lockedOut
        _ = await harness.ask(harness.request()).value
        let notice = harness.presenter.current
        harness.device.problem = nil
        let next = await harness.ask(harness.request("SELECT 2"))
        #expect(harness.presenter.current?.content.subject == .statement("SELECT 2"))
        // Closing the old one must not touch the new one.
        notice?.deny()
        #expect(harness.presenter.current?.content.subject == .statement("SELECT 2"))
        harness.presenter.current?.deny()
        #expect(await next.value == .denied(.deniedByUser))
    }

    @Test func tooManyWrongFingersLeadToThePassword() async throws {
        let harness = ApprovalHarness()
        let answer = await harness.ask(harness.request())
        for _ in 0..<3 {
            await harness.clock.advance(.milliseconds(600))
            try harness.device.answer(.rejected)
            await settle()
        }
        #expect(harness.presenter.current?.flow.rejections == 3)
        await harness.clock.advance(.milliseconds(600))
        harness.device.problem = .lockedOut
        try harness.device.answer(.unavailable(.lockedOut))
        await settle()
        #expect(harness.presenter.current?.flow.phase == .passwordOffered(.lockedOut))
        harness.presenter.current?.deny()
        #expect(await answer.value == .denied(.deniedByUser))
    }

    // MARK: Other questions

    /// A finger meant for a setting must not approve a query that just arrived (SEC-2).
    @Test func aQuestionOfTheAppTakesTheSensor() async throws {
        let harness = ApprovalHarness()
        let answer = await harness.ask(harness.request())
        await harness.clock.advance(.milliseconds(600))
        #expect(harness.device.isSensorOn)
        let setting = Task { await harness.authenticator.authorize(reason: "change a setting", allowsPassword: true) }
        await settle()
        #expect(harness.device.asking.map(\.reason) == ["change a setting"])
        await harness.clock.advance(.seconds(3))
        #expect(harness.device.asking.map(\.reason) == ["change a setting"])
        try harness.device.answer(.succeeded)
        #expect(await setting.value)
        #expect(!harness.device.isSensorOn)
        await harness.clock.advance(.milliseconds(600))
        #expect(harness.device.isSensorOn)
        answer.cancel()
        #expect(await answer.value == .denied(.requesterDisconnected))
    }

    // MARK: Deny all

    @Test func denyAllTellsTheBrokerBeforeItAnswers() async {
        let harness = ApprovalHarness(), broker = FakePending()
        harness.coordinator.connect(to: broker)
        await settle()
        await broker.set(count: 5)
        let answer = await harness.ask(harness.request()), other = await harness.ask(harness.request("SELECT 2"))
        #expect(harness.presenter.current?.waitingCount == 4)
        await harness.clock.advance(.seconds(1))
        harness.presenter.current?.denyAll()
        #expect(!harness.device.isSensorOn)
        #expect(await answer.value == .denied(.deniedByUser))
        #expect(await other.value == .denied(.deniedByUser))
        #expect(await broker.denials == [.deniedByUser])
        #expect(harness.presenter.shown.count == 1)
    }
}
