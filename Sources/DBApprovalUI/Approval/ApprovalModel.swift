import DBAgent
import DBCore
import DBDesign
import DBLanguage
import Foundation
import Observation

/// One request on screen.
@MainActor @Observable
final class ApprovalModel {
    /// Longer statements are prepared away from the main thread.
    private static let immediateLength = 20_000
    /// About what fits in the panel without scrolling.
    private static let visibleRows = 16, charactersPerRow = 68
    /// For a panel that opens where another one went away by itself.
    static let replacementNote = "The request before this one closed without your answer. This is another one."

    let content: ApprovalContent
    /// It took the place of a request that closed while the user could be about to approve it. The requester chooses that moment.
    let isReplacement: Bool
    @ObservationIgnored private(set) lazy var flow = AuthenticationFlow(
        authenticator: authenticator, time: time, reason: content.authenticationReason,
        firstPause: isReplacement ? SensorMachine.replacementPause : SensorMachine.pause
    ) { [weak self] ending in
        switch ending {
        case .authenticated: self?.send(.authenticated)
        case .unavailable: self?.send(.authenticationUnavailable)
        case .stopped: break
        }
    }
    /// `nil` while it is being prepared, and for requests about the schema.
    private(set) var statement: StatementText?
    private(set) var secondsLeft: Int
    private(set) var decision: ApprovalDecision?
    /// For how long the user approves it, and up to what.
    private(set) var duration: ApprovalDuration
    private(set) var level: AgentAction
    /// What the user approves with now. If they chose Touch ID, it is the button only while this Mac does not have it.
    private(set) var method: ApprovalMethod
    /// The button waits as the sensor does, so that a click for something else does not approve (APR-7).
    private(set) var canAllow = false
    /// Requests behind this one.
    var waitingCount = 0
    /// Runs when the user closes a panel whose request is already answered.
    @ObservationIgnored var onClose: (@MainActor () -> Void)?

    @ObservationIgnored private var machine: ApprovalMachine
    @ObservationIgnored private let authenticator: BiometricAuthenticator
    @ObservationIgnored private let chosenMethod: ApprovalMethod
    @ObservationIgnored private let time: Timekeeper
    @ObservationIgnored private var completion: (@MainActor (ApprovalDecision) -> Void)?
    @ObservationIgnored private var isOnScreen = false
    @ObservationIgnored private var work: [Task<Void, Never>] = []
    @ObservationIgnored private var settling: Task<Void, Never>?

    /// - Parameters:
    ///   - standardDuration: what is chosen for the connections that do not say it.
    ///   - completion: runs once, with the answer.
    init(_ request: ApprovalRequest, authenticator: BiometricAuthenticator, method: ApprovalMethod = .touchID,
         standardDuration: ApprovalDuration = .once, time: Timekeeper, isReplacement: Bool = false, completion: @escaping @MainActor (ApprovalDecision) -> Void) {
        content = ApprovalContent(request)
        self.isReplacement = isReplacement
        self.authenticator = authenticator
        chosenMethod = method
        // Already here, so that the panel opens with the size that it will have.
        self.method = authenticator.biometryProblem?.leavesTheButton == true ? .button : method
        machine = ApprovalMachine(request, standardDuration: standardDuration)
        secondsLeft = machine.secondsLeft(at: time.now())
        (duration, level) = (machine.duration, machine.level)
        self.time = time
        self.completion = completion
        flow.onChange = { [weak self] in self?.sensorChanged() }
        work.append(Task { [weak self, time] in
            while (try? await time.sleep(.seconds(1))) != nil {
                guard let self, self.decision == nil else { return }
                self.timePassed()
            }
        })
        prepareStatement()
        timePassed()
    }

    /// The whole statement can be read, or there is none.
    var isReady: Bool {
        if case .statement = content.subject { statement != nil } else { true }
    }

    /// About how many rows it takes, with its long lines folded. None until it is ready.
    var statementRows: Int { statement.map { $0.lineCount + $0.revealed.text.utf16.count / Self.charactersPerRow } ?? 0 }

    /// What to say next to the answers when the statement surely does not fit in the panel (APR-3).
    var longStatementNote: String? {
        guard let statement else { return nil }
        return statementRows > Self.visibleRows ? "Long statement: \(statement.sizeDescription). Read all of it first." : nil
    }

    /// What VoiceOver says when the panel opens.
    var announcement: String { [isReplacement ? Self.replacementNote : nil, content.announcement].compactMap(\.self).joined(separator: " ") }

    /// Why this Mac could not ask the user. The request is already denied.
    var unavailableProblem: BiometryProblem? {
        if case .ended(.unavailable(let problem)) = flow.phase { problem } else { nil }
    }

    func visibilityChanged(_ isVisible: Bool) {
        isOnScreen = isVisible
        updateFlow()
    }

    func usePassword() { flow.usePassword() }

    func choose(_ duration: ApprovalDuration) {
        machine.choose(duration)
        (self.duration, level) = (machine.duration, machine.level)
    }

    func choose(_ level: AgentAction) {
        guard level != self.level else { return }
        machine.choose(level)
        (duration, self.level) = (machine.duration, machine.level)
    }

    /// The button. It does nothing while Touch ID approves.
    func allow() { if canAllow { send(.allowedByUser) } }

    /// Also what Esc does.
    func deny() {
        if decision == nil { send(.deniedByUser) } else { onClose?() }
    }

    func withdraw() { send(.withdrawn) }

    // MARK: -

    private func updateFlow() {
        if chosenMethod == .touchID { if isOnScreen, isReady { flow.appeared() } else { flow.disappeared() } }
        updateButton()
    }

    /// The lid was closed or opened, for example. The flow looks from time to time whether the sensor is back.
    private func sensorChanged() {
        guard chosenMethod == .touchID, decision == nil else { return }
        let new: ApprovalMethod
        switch flow.phase {
        case .hidden, .ended: return
        // macOS is asked again: it can also stop a sensor that works, and that must not lead to an approval without the user.
        case .passwordOffered: new = authenticator.biometryProblem?.leavesTheButton == true ? .button : .touchID
        case .settling, .sensing, .away, .enteringPassword: new = .touchID
        }
        guard new != method else { return }
        method = new
        updateButton()
    }

    /// The pause starts again each time that the user sees the button.
    private func updateButton() {
        settling?.cancel()
        canAllow = false
        guard method == .button, isOnScreen, isReady, decision == nil else { return }
        settling = Task { [weak self, time, pause = isReplacement ? SensorMachine.replacementPause : SensorMachine.pause] in
            guard (try? await time.sleep(pause)) != nil, !Task.isCancelled else { return }
            self?.canAllow = true
        }
    }

    private func timePassed() {
        secondsLeft = machine.secondsLeft(at: time.now())
        send(.timePassed)
    }

    private func send(_ event: ApprovalMachine.Event) {
        machine.handle(event, at: time.now())
        guard let decision = machine.decision, let completion else { return }
        self.decision = decision
        self.completion = nil
        flow.stop()
        settling?.cancel()
        canAllow = false
        for task in work { task.cancel() }
        completion(decision)
    }

    private func prepareStatement() {
        guard case .statement(let text) = content.subject else { return }
        let language = QueryLanguage(engine: content.engine)
        guard text.utf8.count > Self.immediateLength else {
            statement = StatementText(text, language: language)
            return
        }
        work.append(Task { [weak self] in
            let statement = await Task.detached(priority: .userInitiated) { StatementText(text, language: language) }.value
            guard let self, !Task.isCancelled else { return }
            self.statement = statement
            updateFlow()
        })
    }
}
