import AppKit

/// Authenticates the user with Touch ID, or with the password of macOS where that is allowed (APR-5).
///
/// Every question uses a context of its own. Only one of them can use the sensor at a time: otherwise a finger meant for one
/// would answer the other. Use one instance per process.
@MainActor
public final class BiometricAuthenticator {
    private let makeContext: @MainActor () -> any AuthenticationContext
    private var evaluating: AuthenticationAttempt?

    public init(makeContext: @escaping @MainActor () -> any AuthenticationContext = { DeviceAuthenticationContext() }) {
        self.makeContext = makeContext
    }

    /// `nil` when Touch ID can be used now.
    public var biometryProblem: BiometryProblem? { makeContext().biometryProblem }

    /// Asks the user to confirm something in the app, with the dialog of macOS (SEC-2). Anything but `true` refuses it.
    ///
    /// - Parameters:
    ///   - reason: completes “Maki is trying to …”.
    ///   - allowsPassword: whether the password can replace Touch ID when it is not available.
    public func authorize(reason: String, allowsPassword: Bool) async -> Bool {
        let first = makeAttempt()
        if first.biometryProblem == nil {
            let outcome = await first.evaluate(.biometrics, reason: reason)
            // Too many wrong fingers lock the sensor. The user may still know the password.
            guard case .unavailable = outcome else { return outcome == .succeeded }
        }
        guard allowsPassword, !Task.isCancelled else { return false }
        return await makeAttempt().evaluate(.password, reason: reason) == .succeeded
    }

    // MARK: Inside the module

    var isBusy: Bool { evaluating != nil }

    func makeAttempt() -> AuthenticationAttempt { AuthenticationAttempt(context: makeContext(), owner: self) }

    fileprivate func begin(_ attempt: AuthenticationAttempt) {
        evaluating?.interrupt()
        evaluating = attempt
    }

    fileprivate func end(_ attempt: AuthenticationAttempt) {
        if evaluating === attempt { evaluating = nil }
    }
}

/// One context, good for one evaluation.
@MainActor
final class AuthenticationAttempt {
    private let context: any AuthenticationContext
    private let owner: BiometricAuthenticator
    private var completion: (@MainActor (AuthenticationOutcome) -> Void)?
    private var isOver = false

    fileprivate init(context: any AuthenticationContext, owner: BiometricAuthenticator) {
        self.context = context
        self.owner = owner
    }

    var biometryProblem: BiometryProblem? { context.biometryProblem }
    var sensorView: NSView? { context.sensorView }

    /// Takes the sensor before it returns, so that nobody else can take it in between. `completion` runs once.
    func evaluate(_ method: AuthenticationMethod, reason: String, completion: @escaping @MainActor (AuthenticationOutcome) -> Void) {
        guard !isOver else { return completion(.cancelled) }
        self.completion = completion
        owner.begin(self)
        Task { if !isOver { finish(await context.evaluate(method, reason: reason)) } }
    }

    func evaluate(_ method: AuthenticationMethod, reason: String) async -> AuthenticationOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in evaluate(method, reason: reason) { continuation.resume(returning: $0) } }
        } onCancel: {
            Task { @MainActor in self.invalidate() }
        }
    }

    func invalidate() { finish(.cancelled) }

    fileprivate func interrupt() { finish(.interrupted) }

    /// The first ending counts. What macOS says after the context was dropped does not.
    private func finish(_ outcome: AuthenticationOutcome) {
        guard !isOver else { return }
        isOver = true
        owner.end(self)
        context.invalidate()
        let completion = completion
        self.completion = nil
        completion?(outcome)
    }
}
