import AppKit
import Observation

/// The time, replaceable in tests.
struct Timekeeper: Sendable {
    var now: @Sendable () -> Date
    /// Throws when its task is cancelled.
    var sleep: @Sendable (Duration) async throws -> Void

    static let system = Timekeeper(now: { Date() }, sleep: { try await Task.sleep(for: $0, clock: .continuous) })
}

/// One authentication inside a window of the app, from the first look to the answer. It connects a `SensorMachine` with
/// the sensor and the clock.
@MainActor @Observable
final class AuthenticationFlow {
    private var machine: SensorMachine
    /// The view of the current context, already in the window when the sensor turns on.
    private(set) var sensorView: NSView?
    /// Asks macOS to put the app in front, where the sensor of the window works.
    @ObservationIgnored var comeToFront: (@MainActor () -> Void)?
    /// After anything that may have changed `phase`.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?

    @ObservationIgnored private let authenticator: BiometricAuthenticator
    @ObservationIgnored private let time: Timekeeper
    @ObservationIgnored private let reason: String
    @ObservationIgnored private var attempt: AuthenticationAttempt?
    @ObservationIgnored private var completion: (@MainActor (SensorMachine.Ending) -> Void)?

    /// - Parameters:
    ///   - reason: for the dialogs of macOS. It completes “Maki is trying to …”.
    ///   - firstPause: before the sensor turns on for the first time.
    ///   - completion: runs once.
    init(authenticator: BiometricAuthenticator, time: Timekeeper, reason: String, firstPause: Duration = SensorMachine.pause, completion: @escaping @MainActor (SensorMachine.Ending) -> Void) {
        machine = SensorMachine(firstPause: firstPause)
        self.authenticator = authenticator
        self.time = time
        self.reason = reason
        self.completion = completion
    }

    var phase: SensorMachine.Phase { machine.phase }
    var rejections: Int { machine.rejections }
    /// macOS asks in a dialog of its own, for a finger or for the password.
    var hasDialog: Bool { machine.hasDialog }

    /// The user can see everything that this answers.
    func appeared() { send(.appeared(readiness)) }
    func disappeared() { send(.disappeared) }
    /// Whether the app is active and the window has the keyboard.
    func frontChanged(_ isInFront: Bool) { send(.frontChanged(isInFront: isInFront, readiness)) }
    /// After the user went to another window.
    func useSensor() {
        comeToFront?()
        send(.sensorChosen(readiness))
    }
    func usePassword() { send(.passwordChosen) }
    func stop() { send(.stopped) }

    private var readiness: SensorMachine.Readiness {
        if authenticator.isBusy { return .busy }
        return authenticator.biometryProblem.map { .unavailable($0) } ?? .ready
    }

    private func send(_ event: SensorMachine.Event) {
        for effect in machine.handle(event) { perform(effect) }
        onChange?()
        guard case .ended(let ending) = machine.phase, let completion else { return }
        self.completion = nil
        completion(ending)
    }

    private func perform(_ effect: SensorMachine.Effect) {
        let round = machine.round
        switch effect {
        case .discard: replaceAttempt(with: nil)
        case .renew: replaceAttempt(with: authenticator.makeAttempt())
        case .wait(let duration):
            Task { [weak self, time] in
                guard (try? await time.sleep(duration)) != nil, let self else { return }
                send(.waited(round: round, readiness))
            }
        case .evaluate(let method):
            attempt?.evaluate(method, reason: reason) { [weak self] in self?.send(.answered(round: round, $0)) }
        }
    }

    private func replaceAttempt(with new: AuthenticationAttempt?) {
        attempt?.invalidate()
        attempt = new
        // Asking for the view is what keeps macOS from opening its dialog.
        sensorView = machine.phase == .settling && machine.surface == .window ? new?.sensorView : nil
    }
}
