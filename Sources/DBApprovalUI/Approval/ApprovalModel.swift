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
        authenticator: authenticator, time: time, reason: content.authenticationReason, allowsPassword: allowsPassword,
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
    /// "Deny all" was chosen and the broker is taking back the other requests.
    private(set) var isDenyingAll = false
    /// Requests behind this one.
    var waitingCount = 0
    /// Runs when the user closes a panel whose request is already answered.
    @ObservationIgnored var onClose: (@MainActor () -> Void)?

    @ObservationIgnored private var machine: ApprovalMachine
    @ObservationIgnored private let authenticator: BiometricAuthenticator
    @ObservationIgnored private let allowsPassword: Bool
    @ObservationIgnored private let time: Timekeeper
    @ObservationIgnored private let denyOthers: @MainActor () async -> Void
    @ObservationIgnored private var completion: (@MainActor (ApprovalDecision) -> Void)?
    @ObservationIgnored private var isOnScreen = false
    @ObservationIgnored private var work: [Task<Void, Never>] = []

    /// - Parameters:
    ///   - denyOthers: denies the requests that wait. It returns once they cannot be shown any more.
    ///   - completion: runs once, with the answer.
    init(_ request: ApprovalRequest, authenticator: BiometricAuthenticator, allowsPassword: Bool, time: Timekeeper,
         isReplacement: Bool = false, denyOthers: @escaping @MainActor () async -> Void, completion: @escaping @MainActor (ApprovalDecision) -> Void) {
        content = ApprovalContent(request)
        self.isReplacement = isReplacement
        self.authenticator = authenticator
        self.allowsPassword = allowsPassword
        machine = ApprovalMachine(request)
        secondsLeft = machine.secondsLeft(at: time.now())
        self.time = time
        self.denyOthers = denyOthers
        self.completion = completion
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

    /// What to say next to the sensor when the statement surely does not fit in the panel (APR-3).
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

    /// Also what Esc does.
    func deny() {
        if decision == nil { send(.deniedByUser) } else { onClose?() }
    }

    /// The others go first: answering this one would bring the next one to the screen (APR-7).
    func denyAll() {
        guard decision == nil, !isDenyingAll else { return }
        isDenyingAll = true
        flow.stop()
        Task {
            await denyOthers()
            send(.deniedByUser)
        }
    }

    func withdraw() { send(.withdrawn) }

    // MARK: -

    private func updateFlow() {
        if isOnScreen, isReady { flow.appeared() } else { flow.disappeared() }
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
