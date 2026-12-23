import AppKit

/// An alert that belongs to no window.
@MainActor
struct Notice {
    var title: String
    var message: String
    var confirmation: String?

    /// Waits for the user. True if there was something to confirm and they did.
    /// Call it from the run loop and not from a task: a task here would stop all the others of the main actor.
    @discardableResult
    func runModal() -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let confirmation {
            alert.alertStyle = .warning
            let button = alert.addButton(withTitle: confirmation)
            button.hasDestructiveAction = true
            // Return must not lose work.
            button.keyEquivalent = ""
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        }
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn && confirmation != nil
    }

    /// For tasks.
    @discardableResult
    func present() async -> Bool {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { continuation.resume(returning: runModal()) } }
        }
    }
}
