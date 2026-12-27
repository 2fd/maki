import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// Why Touch ID cannot be used at this moment.
public enum BiometryProblem: Sendable, Hashable, CaseIterable {
    /// No sensor, or the lid is closed. macOS does not tell them apart in a reliable way.
    case notAvailable
    case notEnrolled
    /// Too many fingers that did not match. The password of macOS unlocks it.
    case lockedOut
    /// The keyboard with the sensor is not connected.
    case disconnected
}

public enum AuthenticationMethod: Sendable, Hashable {
    case biometrics
    /// The password of macOS, in a dialog of the system.
    case password
}

public enum AuthenticationOutcome: Sendable, Hashable {
    case succeeded
    /// The finger or the password did not match.
    case rejected
    /// Closed by the user, by macOS or by the app.
    case cancelled
    /// The app asked something else that needs the sensor.
    case interrupted
    case unavailable(BiometryProblem)
}

/// Asks macOS to authenticate the user, once. `DeviceAuthenticationContext` is the real one; tests have a fake.
@MainActor
public protocol AuthenticationContext: AnyObject {
    /// `nil` when Touch ID can be used now.
    var biometryProblem: BiometryProblem? { get }
    /// Shows the state of the sensor inside a window of the app. Asking for it stops macOS from showing its own dialog.
    var sensorView: NSView? { get }
    /// Must end with `.cancelled` after `invalidate()`.
    func evaluate(_ method: AuthenticationMethod, reason: String) async -> AuthenticationOutcome
    func invalidate()
}

/// One `LAContext`. Results are never reused, not even the finger that unlocked the Mac.
@MainActor
public final class DeviceAuthenticationContext: AuthenticationContext {
    private let context = LAContext()
    private lazy var embeddedView = LAAuthenticationView(context: context, controlSize: .regular)

    public init() { context.touchIDAuthenticationAllowableReuseDuration = 0 }

    public var biometryProblem: BiometryProblem? {
        var error: NSError?
        guard !context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return nil }
        return error.flatMap(Self.problem) ?? .notAvailable
    }

    public var sensorView: NSView? { embeddedView }

    public func evaluate(_ method: AuthenticationMethod, reason: String) async -> AuthenticationOutcome {
        // The password is offered by the app, and only without Touch ID (APR-5).
        if method == .biometrics { context.localizedFallbackTitle = "" }
        let policy: LAPolicy = method == .biometrics ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { succeeded, error in
                continuation.resume(returning: succeeded ? .succeeded : Self.outcome(of: error))
            }
        }
    }

    public func invalidate() { context.invalidate() }

    private nonisolated static func outcome(of error: (any Error)?) -> AuthenticationOutcome {
        guard let error = error as NSError? else { return .cancelled }
        if let problem = problem(error) { return .unavailable(problem) }
        guard error.domain == LAErrorDomain else { return .cancelled }
        switch LAError.Code(rawValue: error.code) {
        case .authenticationFailed: return .rejected
        // Without a password for the user there is no other way to authenticate.
        case .passcodeNotSet: return .unavailable(.notAvailable)
        default: return .cancelled
        }
    }

    nonisolated static func problem(_ error: NSError) -> BiometryProblem? {
        guard error.domain == LAErrorDomain else { return nil }
        return switch LAError.Code(rawValue: error.code) {
        case .biometryNotAvailable: .notAvailable
        case .biometryNotEnrolled: .notEnrolled
        case .biometryLockout: .lockedOut
        case .biometryNotPaired, .biometryDisconnected: .disconnected
        default: nil
        }
    }
}

extension BiometryProblem {
    /// Whether requests are approved with the button meanwhile. Not when the sensor is locked: whoever has the wrong finger could lock it, and then click.
    var leavesTheButton: Bool { self != .lockedOut }

    /// One sentence for the user.
    public var explanation: String {
        switch self {
        case .notAvailable: "Touch ID isn’t available. The lid may be closed, or this Mac has no sensor."
        case .notEnrolled: "Touch ID isn’t set up on this Mac."
        case .lockedOut: "Touch ID is locked after too many tries."
        case .disconnected: "The keyboard with Touch ID isn’t connected."
        }
    }
}
