import AppKit

/// Which app is in front, as macOS says. Replaceable in tests.
@MainActor
struct Foreground {
    var isActive: () -> Bool
    /// macOS takes a moment, and it may refuse.
    var activate: () -> Void
    /// What gives the front back to the app that has it now. `nil` if that is this one.
    var wayBack: () -> (() -> Void)?

    static let system = Foreground(
        isActive: { NSApplication.shared.isActive }, activate: { NSApplication.shared.activate() },
        wayBack: {
            guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return nil }
            return {
                guard !app.isTerminated else { return }
                NSApplication.shared.yieldActivation(to: app)
                app.activate(from: .current)
            }
        })
}

/// Brings the app to the front while it asks something, and gives the front back to the app where the user was (APR-6).
///
/// The lock and the approvals share one: unlocking for an agent is followed by its request, and both go back to the same app.
@MainActor
final class FocusKeeper {
    static let shared = FocusKeeper()
    /// The next question may come right after an answer.
    private static let pause = Duration.milliseconds(150)
    /// How late macOS may still bring the app to the front.
    private static let activationLimit = Duration.seconds(1)

    private let foreground: Foreground
    private var wayBack: (() -> Void)?
    private var returning: Task<Void, Never>?
    private var activationAsked: ContinuousClock.Instant?

    init(_ foreground: Foreground = .system) { self.foreground = foreground }

    var isActive: Bool { foreground.isActive() }
    /// The app asked to be in front a moment ago.
    var isActivating: Bool { activationAsked.map { .now - $0 < Self.activationLimit } ?? false }

    /// The sensor in a window only works in the app that is in front.
    func activate() {
        guard !isActive else { return }
        activationAsked = .now
        foreground.activate()
    }

    func remember() {
        if let returning {
            returning.cancel()
            self.returning = nil
        } else {
            wayBack = foreground.wayBack()
        }
    }

    /// Only if this app came to the front in the meantime. If the user went elsewhere, that is where they want to be.
    func restore() {
        guard wayBack != nil, returning == nil else { return }
        returning = Task { [weak self] in
            repeat {
                guard (try? await Task.sleep(for: Self.pause)) != nil, !Task.isCancelled else { return }
            } while self?.isStillActivating == true
            self?.goBack()
        }
    }

    private var isStillActivating: Bool { !isActive && isActivating }

    private func goBack() {
        returning = nil
        if isActive { wayBack?() }
        wayBack = nil
    }
}
