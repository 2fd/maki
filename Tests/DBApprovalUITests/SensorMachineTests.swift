import Foundation
import Testing
@testable import DBApprovalUI

/// When the sensor is on, and when the password can replace it (APR-5, APR-7).
struct SensorMachineTests {
    private func sensing(allowsPassword: Bool = true) -> SensorMachine {
        var machine = SensorMachine(allowsPassword: allowsPassword)
        #expect(machine.handle(.frontChanged(isInFront: true, .ready)) == [])
        _ = machine.handle(.appeared(.ready))
        _ = machine.handle(.waited(round: machine.round, .ready))
        #expect(machine.phase == .sensing)
        return machine
    }

    @Test func theSensorWaitsAfterTheContentAppears() {
        var machine = SensorMachine(allowsPassword: true)
        #expect(machine.phase == .hidden)
        #expect(machine.handle(.appeared(.ready)) == [.renew, .wait(.milliseconds(600))])
        #expect(machine.phase == .settling)
        #expect(machine.handle(.waited(round: machine.round, .ready)) == [.evaluate(.biometrics)])
        #expect(machine.phase == .sensing)
        #expect(machine.handle(.answered(round: machine.round, .succeeded)) == [.discard])
        #expect(machine.phase == .ended(.authenticated))
    }

    @Test func hidingTurnsTheSensorOffAndShowingStartsAgain() {
        var machine = sensing()
        let round = machine.round
        #expect(machine.handle(.disappeared) == [.discard])
        #expect(machine.phase == .hidden)
        // The finger landed right when the window was covered.
        #expect(machine.handle(.answered(round: round, .succeeded)) == [])
        #expect(machine.phase == .hidden)
        #expect(machine.handle(.appeared(.ready)) == [.renew, .wait(.milliseconds(600))])
    }

    @Test func aWaitOfAnEarlierRoundIsIgnored() {
        var machine = SensorMachine(allowsPassword: true)
        _ = machine.handle(.appeared(.ready))
        let old = machine.round
        _ = machine.handle(.disappeared)
        _ = machine.handle(.appeared(.ready))
        #expect(machine.handle(.waited(round: old, .ready)) == [])
        #expect(machine.phase == .settling)
    }

    @Test func anotherQuestionDelaysTheSensorByAFullPause() {
        var machine = SensorMachine(allowsPassword: true)
        _ = machine.handle(.appeared(.busy))
        for _ in 0..<3 { #expect(machine.handle(.waited(round: machine.round, .busy)) == [.wait(.milliseconds(600))]) }
        #expect(machine.phase == .settling)
        #expect(machine.handle(.waited(round: machine.round, .ready)) == [.evaluate(.biometrics)])
        #expect(machine.handle(.answered(round: machine.round, .interrupted)) == [.renew, .wait(.milliseconds(600))])
        #expect(machine.rejections == 0)
    }

    @Test func aWrongFingerAsksAgain() {
        var machine = sensing()
        #expect(machine.handle(.answered(round: machine.round, .rejected)) == [.renew, .wait(.milliseconds(600))])
        #expect(machine.rejections == 1)
        #expect(machine.phase == .settling)
    }

    @Test(arguments: BiometryProblem.allCases)
    func withoutBiometryThePolicyDecides(_ problem: BiometryProblem) {
        var open = SensorMachine(allowsPassword: true)
        #expect(open.handle(.appeared(.unavailable(problem))) == [.discard, .wait(.seconds(1))])
        #expect(open.phase == .passwordOffered(problem))
        var strict = SensorMachine(allowsPassword: false)
        #expect(strict.handle(.appeared(.unavailable(problem))) == [.discard])
        #expect(strict.phase == .ended(.unavailable(problem)))
        // Also when it stops working halfway, for example after too many wrong fingers.
        var locked = sensing(allowsPassword: false)
        _ = locked.handle(.answered(round: locked.round, .unavailable(.lockedOut)))
        #expect(locked.phase == .ended(.unavailable(.lockedOut)))
    }

    @Test func thePasswordIsNeverOfferedWhileTouchIDWorks() {
        for var machine in [SensorMachine(allowsPassword: true), sensing()] {
            let phase = machine.phase
            #expect(machine.handle(.passwordChosen) == [])
            #expect(machine.phase == phase)
        }
    }

    @Test func thePasswordCanBeTriedAgain() {
        var machine = SensorMachine(allowsPassword: true)
        _ = machine.handle(.appeared(.unavailable(.notEnrolled)))
        #expect(machine.handle(.passwordChosen) == [.renew, .evaluate(.password)])
        _ = machine.handle(.answered(round: machine.round, .cancelled))
        #expect(machine.phase == .passwordOffered(.notEnrolled))
        #expect(machine.rejections == 0)
        _ = machine.handle(.passwordChosen)
        _ = machine.handle(.answered(round: machine.round, .rejected))
        #expect(machine.phase == .passwordOffered(.notEnrolled))
        #expect(machine.rejections == 1)
        _ = machine.handle(.passwordChosen)
        #expect(machine.rejections == 0)
        _ = machine.handle(.answered(round: machine.round, .succeeded))
        #expect(machine.phase == .ended(.authenticated))
    }

    /// The note under the question must not say that a password was wrong when it was a finger.
    @Test func aWrongFingerSaysNothingAboutThePassword() {
        var machine = sensing()
        _ = machine.handle(.answered(round: machine.round, .rejected))
        _ = machine.handle(.waited(round: machine.round, .ready))
        _ = machine.handle(.answered(round: machine.round, .unavailable(.lockedOut)))
        #expect(machine.phase == .passwordOffered(.lockedOut) && machine.rejections == 0)
        _ = machine.handle(.passwordChosen)
        _ = machine.handle(.answered(round: machine.round, .rejected))
        // The checks every second do not erase it.
        _ = machine.handle(.waited(round: machine.round, .unavailable(.lockedOut)))
        #expect(machine.rejections == 1)
        _ = machine.handle(.waited(round: machine.round, .ready))
        #expect(machine.phase == .settling && machine.rejections == 0)
    }

    @Test func openingTheLidBringsTheSensorBack() {
        var machine = SensorMachine(allowsPassword: true)
        _ = machine.handle(.appeared(.unavailable(.notAvailable)))
        #expect(machine.handle(.waited(round: machine.round, .unavailable(.disconnected))) == [.discard, .wait(.seconds(1))])
        #expect(machine.phase == .passwordOffered(.disconnected))
        #expect(machine.handle(.waited(round: machine.round, .busy)) == [.wait(.seconds(1))])
        #expect(machine.handle(.waited(round: machine.round, .ready)) == [.renew, .wait(.milliseconds(600))])
        #expect(machine.phase == .settling)
    }

    @Test func thePasswordDialogMayCoverTheWindow() {
        var machine = SensorMachine(allowsPassword: true)
        _ = machine.handle(.appeared(.unavailable(.notAvailable)))
        _ = machine.handle(.passwordChosen)
        #expect(machine.handle(.disappeared) == [])
        #expect(machine.phase == .enteringPassword(.notAvailable))
        // Closed while the window is still hidden: nothing may turn on by itself.
        #expect(machine.handle(.answered(round: machine.round, .cancelled)) == [.discard])
        #expect(machine.phase == .hidden)
    }

    @Test func aSensorThatKeepsStoppingIsGivenUp() {
        for allowsPassword in [true, false] {
            var machine = sensing(allowsPassword: allowsPassword)
            for _ in 1..<SensorMachine.maximumCancellations {
                #expect(machine.handle(.answered(round: machine.round, .cancelled)) == [.renew, .wait(.milliseconds(600))])
                _ = machine.handle(.waited(round: machine.round, .ready))
            }
            _ = machine.handle(.answered(round: machine.round, .cancelled))
            #expect(machine.phase == (allowsPassword ? .passwordOffered(.notAvailable) : .ended(.unavailable(.notAvailable))))
            _ = machine.handle(.waited(round: machine.round, .ready))
            #expect(machine.phase != .settling)
        }
    }

    // MARK: Surfaces

    @Test func theSensorFollowsTheKeyboard() {
        var machine = SensorMachine(allowsPassword: true)
        _ = machine.handle(.appeared(.ready))
        // Behind another app since the start: macOS asks in a dialog.
        _ = machine.handle(.waited(round: machine.round, .ready))
        #expect(machine.phase == .sensing && machine.surface == .dialog && machine.hasDialog)
        let round = machine.round
        #expect(machine.handle(.frontChanged(isInFront: true, .busy)) == [.renew, .wait(.milliseconds(600))])
        #expect(machine.phase == .settling && machine.surface == .window && !machine.hasDialog)
        #expect(machine.handle(.answered(round: round, .succeeded)) == [])
        #expect(machine.handle(.frontChanged(isInFront: true, .ready)) == [])
        _ = machine.handle(.waited(round: machine.round, .ready))
        #expect(machine.phase == .sensing && !machine.hasDialog)
        // The user goes away: nothing opens by itself until they come back or ask for it.
        #expect(machine.handle(.frontChanged(isInFront: false, .busy)) == [.discard])
        #expect(machine.phase == .away)
        #expect(machine.handle(.frontChanged(isInFront: true, .ready)) == [.renew, .wait(.milliseconds(600))])
        _ = machine.handle(.frontChanged(isInFront: false, .ready))
        #expect(machine.handle(.sensorChosen(.ready)) == [.renew, .wait(.milliseconds(600))])
        #expect(machine.phase == .settling && machine.surface == .dialog)
    }

    @Test func aClosedOrCoveredDialogStaysClosed() {
        func inDialog() -> SensorMachine {
            var machine = SensorMachine(allowsPassword: true)
            _ = machine.handle(.appeared(.ready))
            _ = machine.handle(.waited(round: machine.round, .ready))
            return machine
        }
        var closed = inDialog()
        #expect(closed.handle(.answered(round: closed.round, .cancelled)) == [.discard])
        #expect(closed.phase == .away)
        // For example the screen was locked: the finger that unlocks it must not find the dialog.
        var covered = inDialog()
        #expect(covered.handle(.disappeared) == [.discard])
        #expect(covered.handle(.appeared(.ready)) == [.discard])
        #expect(covered.phase == .away)
        // Wrong fingers do not close it for good.
        var wrong = inDialog()
        #expect(wrong.handle(.answered(round: wrong.round, .rejected)) == [.renew, .wait(.milliseconds(600))])
        #expect(wrong.surface == .dialog && wrong.rejections == 1)
    }

    @Test func aMissingSensorOffersThePasswordInAnyWindow() {
        var machine = sensing()
        _ = machine.handle(.frontChanged(isInFront: false, .busy))
        #expect(machine.handle(.sensorChosen(.unavailable(.notAvailable))) == [.discard, .wait(.seconds(1))])
        #expect(machine.phase == .passwordOffered(.notAvailable))
        // Going to another window keeps the offer. The sensor that comes back there waits for the user.
        #expect(machine.handle(.frontChanged(isInFront: true, .unavailable(.notAvailable))) == [])
        #expect(machine.handle(.frontChanged(isInFront: false, .unavailable(.notAvailable))) == [])
        #expect(machine.phase == .passwordOffered(.notAvailable))
        #expect(machine.handle(.waited(round: machine.round, .ready)) == [.discard])
        #expect(machine.phase == .away)
    }

    @Test func theFirstPauseCanBeLonger() {
        var machine = SensorMachine(allowsPassword: true, firstPause: .seconds(2))
        #expect(machine.handle(.appeared(.ready)) == [.renew, .wait(.seconds(2))])
        #expect(machine.handle(.waited(round: machine.round, .busy)) == [.wait(.seconds(2))])
        // Hiding the panel, or moving to it, does not shorten it.
        _ = machine.handle(.disappeared)
        #expect(machine.handle(.appeared(.ready)) == [.renew, .wait(.seconds(2))])
        #expect(machine.handle(.frontChanged(isInFront: true, .ready)) == [.renew, .wait(.seconds(2))])
        _ = machine.handle(.waited(round: machine.round, .ready))
        #expect(machine.handle(.answered(round: machine.round, .rejected)) == [.renew, .wait(.milliseconds(600))])
    }

    /// Whatever happens and in any order: the sensor is on only after a pause with the content in view, and the only way to
    /// `authenticated` is a success of the current question.
    @Test func noOrderOfEventsOpensAShortcut() {
        var random = SplitMix(state: 42)
        for _ in 0..<4_000 {
            var machine = SensorMachine(allowsPassword: random.next(2) == 0)
            var isVisible = false, isInFront = false, mayOpenDialog = true
            for _ in 0..<30 {
                let before = machine
                let round = random.next(4) == 0 ? max(0, machine.round - 1) : machine.round
                let readiness = [SensorMachine.Readiness.ready, .busy, .unavailable(.notAvailable)][random.next(3)]
                let outcome = [AuthenticationOutcome.succeeded, .rejected, .cancelled, .interrupted, .unavailable(.lockedOut)][random.next(5)]
                let event = [SensorMachine.Event.appeared(readiness), .disappeared, .waited(round: round, readiness), .passwordChosen,
                             .answered(round: round, outcome), .frontChanged(isInFront: random.next(2) == 0, readiness), .sensorChosen(readiness),
                             .stopped][random.next(20) == 0 ? 7 : random.next(7)]
                let effects = machine.handle(event)
                if case .appeared = event { isVisible = true }
                if event == .disappeared { isVisible = false }
                if case .frontChanged(let isNow, _) = event {
                    if isInFront, !isNow { mayOpenDialog = false }
                    isInFront = isNow
                }
                // Closed by the user, or by macOS when the screen is locked.
                if before.phase == .sensing, before.hasDialog, event == .disappeared || event == .answered(round: before.round, .cancelled) { mayOpenDialog = false }
                if case .sensorChosen = event, before.phase == .away { mayOpenDialog = true }
                if effects.contains(.evaluate(.biometrics)) {
                    #expect(before.phase == .settling && isVisible && event == .waited(round: before.round, .ready))
                    #expect(isInFront ? !machine.hasDialog : machine.hasDialog && mayOpenDialog)
                }
                if effects.contains(.evaluate(.password)) { #expect(machine.allowsPassword && event == .passwordChosen) }
                if machine.phase == .ended(.authenticated), before.phase != machine.phase {
                    #expect(before.phase == .sensing || before.phase.isPassword)
                    #expect(event == .answered(round: before.round, .succeeded))
                }
                if case .ended = before.phase { #expect(machine == before && effects.isEmpty) }
            }
        }
    }
}

private extension SensorMachine.Phase {
    var isPassword: Bool { if case .enteringPassword = self { true } else { false } }
}

private struct SplitMix {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((value ^ (value >> 31)) % UInt64(bound))
    }
}
