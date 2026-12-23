import Foundation

/// Decides when the sensor is on, where macOS shows it, and when the password can replace it (APR-5, APR-7). Without clocks or
/// devices: it takes events and says what to do.
struct SensorMachine: Sendable, Equatable {
    /// The time between showing something and accepting a finger, so that one that was already there does not answer.
    static let pause = Duration.milliseconds(600)
    /// The same when this took the place of another question that the user was about to answer. The finger may already be on its way.
    static let replacementPause = Duration.seconds(2)
    /// How often to look whether Touch ID is back, for example because the lid was opened.
    static let recheck = Duration.seconds(1)
    /// macOS may refuse the sensor over and over without saying why.
    static let maximumCancellations = 5

    enum Phase: Sendable, Equatable {
        /// The user cannot see what is being asked.
        case hidden
        case settling
        case sensing
        /// The user went to another window, or closed the dialog of macOS. The sensor stays off until they come back.
        case away
        case passwordOffered(BiometryProblem)
        case enteringPassword(BiometryProblem)
        case ended(Ending)
    }

    /// Where macOS waits for the finger.
    enum Surface: Sendable, Equatable {
        /// Inside the window of the app. macOS stops that sensor unless the app is active and the window has the keyboard.
        case window
        /// A dialog of macOS, which works over any app.
        case dialog
    }

    enum Ending: Sendable, Equatable {
        case authenticated
        case unavailable(BiometryProblem)
        case stopped
    }

    enum Readiness: Sendable, Equatable {
        case ready
        /// Another question has the sensor.
        case busy
        case unavailable(BiometryProblem)
    }

    enum Event: Sendable, Equatable {
        case appeared(Readiness)
        case disappeared
        /// Whether the app is active and the window has the keyboard.
        case frontChanged(isInFront: Bool, Readiness)
        /// The button to use Touch ID again.
        case sensorChosen(Readiness)
        /// The wait of this round passed.
        case waited(round: Int, Readiness)
        case passwordChosen
        case answered(round: Int, AuthenticationOutcome)
        case stopped
    }

    enum Effect: Sendable, Equatable {
        /// Drops the current context.
        case discard
        /// Drops the current context and makes a new one, for the current `surface`.
        case renew
        case wait(Duration)
        case evaluate(AuthenticationMethod)
    }

    let allowsPassword: Bool
    /// Before the sensor turns on for the first time.
    private let firstPause: Duration
    private(set) var phase = Phase.hidden
    /// How many fingers or passwords did not match.
    private(set) var rejections = 0
    /// Waits and answers belong to a round. Those of an earlier one are ignored.
    private(set) var round = 0
    private var isVisible = false
    private var isInFront = false
    /// A dialog may open by itself over the app where the user was when the question arrived. It must not follow them after they left
    /// the window or closed the dialog.
    private var mayOpenDialog = true
    private var hasSensed = false
    private var cancellations = 0

    init(allowsPassword: Bool, firstPause: Duration = SensorMachine.pause) {
        self.allowsPassword = allowsPassword
        self.firstPause = firstPause
    }

    var surface: Surface { isInFront ? .window : .dialog }
    /// A dialog of macOS is open, for a finger or for the password.
    var hasDialog: Bool {
        switch phase {
        case .sensing: surface == .dialog
        case .enteringPassword: true
        case .hidden, .settling, .away, .passwordOffered, .ended: false
        }
    }

    mutating func handle(_ event: Event) -> [Effect] {
        if case .ended = phase { return [] }
        switch event {
        case .appeared(let readiness):
            isVisible = true
            return phase == .hidden ? enter(readiness) : []
        case .disappeared:
            isVisible = false
            // The dialog for the password covers the window, and it says by itself what it asks.
            if case .enteringPassword = phase { return [] }
            if hasDialog { mayOpenDialog = false }
            return move(to: .hidden, [.discard])
        case .frontChanged(let isInFront, let readiness):
            guard isInFront != self.isInFront else { return [] }
            self.isInFront = isInFront
            if !isInFront { mayOpenDialog = false }
            // The context belongs to one of the two surfaces.
            return [.settling, .sensing, .away].contains(phase) ? enter(readiness) : []
        case .sensorChosen(let readiness):
            guard phase == .away else { return [] }
            mayOpenDialog = true
            return enter(readiness)
        case .waited(let round, let readiness):
            return round == self.round ? waited(readiness) : []
        case .passwordChosen:
            guard case .passwordOffered(let problem) = phase else { return [] }
            rejections = 0
            return move(to: .enteringPassword(problem), [.renew, .evaluate(.password)])
        case .answered(let round, let outcome):
            return round == self.round ? answered(outcome) : []
        case .stopped:
            return move(to: .ended(.stopped), [.discard])
        }
    }

    private mutating func move(to phase: Phase, _ effects: [Effect]) -> [Effect] {
        self.phase = phase
        round += 1
        return effects
    }

    private mutating func enter(_ readiness: Readiness) -> [Effect] {
        guard isVisible else { return move(to: .hidden, [.discard]) }
        let asksForPassword = switch readiness {
        case .ready, .busy: false
        case .unavailable: true
        }
        // A wrong finger says nothing about the password, nor the other way round.
        if asksForPassword != phase.isAboutPassword { rejections = 0 }
        switch readiness {
        case .ready, .busy:
            guard isInFront || mayOpenDialog else { return move(to: .away, [.discard]) }
            return move(to: .settling, [.renew, .wait(hasSensed ? Self.pause : firstPause)])
        case .unavailable(let problem):
            guard allowsPassword else { return move(to: .ended(.unavailable(problem)), [.discard]) }
            return move(to: .passwordOffered(problem), [.discard, .wait(Self.recheck)])
        }
    }

    private mutating func waited(_ readiness: Readiness) -> [Effect] {
        switch phase {
        case .settling:
            switch readiness {
            case .ready:
                hasSensed = true
                return move(to: .sensing, [.evaluate(.biometrics)])
            // The full pause again once the sensor is free: the finger that answered the other question is still there.
            case .busy: return move(to: .settling, [.wait(hasSensed ? Self.pause : firstPause)])
            case .unavailable: return enter(readiness)
            }
        case .passwordOffered(let problem):
            switch readiness {
            case .unavailable: return enter(readiness)
            case .ready where cancellations < Self.maximumCancellations: return enter(readiness)
            case .ready, .busy: return move(to: .passwordOffered(problem), [.wait(Self.recheck)])
            }
        case .hidden, .sensing, .away, .enteringPassword, .ended: return []
        }
    }

    private mutating func answered(_ outcome: AuthenticationOutcome) -> [Effect] {
        switch (phase, outcome) {
        case (.sensing, .succeeded), (.enteringPassword, .succeeded):
            return move(to: .ended(.authenticated), [.discard])
        case (.sensing, .rejected):
            rejections += 1
            return enter(.ready)
        case (.sensing, .interrupted):
            return enter(.ready)
        // The user closed the dialog, for example to read what is under it. Opening it again would be a nuisance.
        case (.sensing, .cancelled) where surface == .dialog:
            mayOpenDialog = false
            return enter(.ready)
        case (.sensing, .cancelled):
            cancellations += 1
            return enter(cancellations < Self.maximumCancellations ? .ready : .unavailable(.notAvailable))
        case (.sensing, .unavailable(let problem)):
            return enter(.unavailable(problem))
        case (.enteringPassword(let problem), .rejected):
            rejections += 1
            return enter(.unavailable(problem))
        case (.enteringPassword(let problem), .cancelled), (.enteringPassword(let problem), .interrupted):
            return enter(.unavailable(problem))
        case (.enteringPassword, .unavailable(let problem)):
            return move(to: .ended(.unavailable(problem)), [.discard])
        default: return []
        }
    }
}

private extension SensorMachine.Phase {
    var isAboutPassword: Bool {
        switch self {
        case .passwordOffered, .enteringPassword: true
        case .hidden, .settling, .sensing, .away, .ended: false
        }
    }
}
