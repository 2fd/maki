import Foundation
import LocalAuthentication
import Testing
@testable import DBApprovalUI

/// The questions that the app itself makes (SEC-2).
@MainActor
struct AuthenticatorTests {
    private let device = FakeDevice()

    private func authorize(allowsPassword: Bool = true, _ authenticator: BiometricAuthenticator) async -> Task<Bool, Never> {
        let task = Task { await authenticator.authorize(reason: "do something", allowsPassword: allowsPassword) }
        await settle()
        return task
    }

    @Test(arguments: [(AuthenticationOutcome.succeeded, true), (.rejected, false), (.cancelled, false)])
    func onlyASuccessConfirms(_ outcome: AuthenticationOutcome, _ isConfirmed: Bool) async throws {
        let answer = await authorize(device.authenticator())
        #expect(device.methods == [.biometrics])
        try device.answer(outcome)
        #expect(await answer.value == isConfirmed)
        #expect(device.methods == [.biometrics])
    }

    @Test func thePasswordIsForMacsWithoutTouchID() async throws {
        device.problem = .notEnrolled
        #expect(await authorize(allowsPassword: false, device.authenticator()).value == false)
        #expect(device.methods.isEmpty)
        let answer = await authorize(device.authenticator())
        #expect(device.methods == [.password])
        try device.answer(.succeeded)
        #expect(await answer.value)
    }

    @Test func aSensorThatLocksLeadsToThePassword() async throws {
        let answer = await authorize(device.authenticator())
        try device.answer(.unavailable(.lockedOut))
        await settle()
        #expect(device.methods == [.biometrics, .password])
        try device.answer(.succeeded)
        #expect(await answer.value)
        let strict = await authorize(allowsPassword: false, device.authenticator())
        try device.answer(.unavailable(.lockedOut))
        #expect(await strict.value == false)
    }

    @Test func aNewQuestionEndsTheOneBefore() async throws {
        let authenticator = device.authenticator()
        let first = await authorize(authenticator), second = await authorize(authenticator)
        #expect(await first.value == false)
        #expect(device.asking.count == 1)
        try device.answer(.succeeded)
        #expect(await second.value)
        #expect(!authenticator.isBusy)
    }

    @Test func cancellingTheTaskClosesTheQuestion() async {
        let authenticator = device.authenticator()
        let answer = await authorize(authenticator)
        answer.cancel()
        #expect(await answer.value == false)
        #expect(device.asking.isEmpty)
        #expect(!authenticator.isBusy)
    }

    /// Nothing hangs if macOS never says that it stopped, and what it says later does not count.
    @Test func aLateSuccessDoesNotCount() async {
        let authenticator = device.authenticator()
        let attempt = authenticator.makeAttempt()
        device.contexts.last?.ignoresInvalidation = true
        var outcomes: [AuthenticationOutcome] = []
        attempt.evaluate(.biometrics, reason: "test") { outcomes.append($0) }
        await settle()
        attempt.invalidate()
        #expect(outcomes == [.cancelled])
        device.contexts.last?.answer(.succeeded)
        await settle()
        #expect(outcomes == [.cancelled])
        attempt.evaluate(.biometrics, reason: "again") { outcomes.append($0) }
        #expect(outcomes == [.cancelled, .cancelled])
    }

    @Test func errorsOfMacOSHaveAMeaning() {
        func problem(_ code: LAError.Code) -> BiometryProblem? {
            DeviceAuthenticationContext.problem(NSError(domain: LAErrorDomain, code: code.rawValue))
        }
        #expect(problem(.biometryNotAvailable) == .notAvailable)
        #expect(problem(.biometryNotEnrolled) == .notEnrolled)
        #expect(problem(.biometryLockout) == .lockedOut)
        #expect(problem(.biometryNotPaired) == .disconnected)
        #expect(problem(.biometryDisconnected) == .disconnected)
        #expect(problem(.userCancel) == nil)
        #expect(DeviceAuthenticationContext.problem(NSError(domain: NSCocoaErrorDomain, code: LAError.Code.biometryLockout.rawValue)) == nil)
    }

    /// Nothing is evaluated here: the sandbox has no sensor.
    @Test func theViewOfMacOSFitsInItsPlace() throws {
        let view = try #require(DeviceAuthenticationContext().sensorView)
        #expect(view.fittingSize == CGSize(width: SensorView.size, height: SensorView.size))
    }
}
