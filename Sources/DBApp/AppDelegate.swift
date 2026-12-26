import AppKit
import DBCore

/// The life of the app: what it shows when it opens and when it comes back, and how it ends.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let services: AppServices
    private let isActive: () -> Bool
    private var reception = Reception()
    private var isQuitting = false
    /// After an answer, the app gives the front back to the one where the user was. That takes less than this.
    private static let returnLimit = Duration.seconds(1)

    /// SwiftUI creates it like this.
    override convenience init() { self.init(services: .live()) { NSApplication.shared.isActive } }

    init(services: AppServices, isActive: @escaping () -> Bool) {
        self.services = services
        self.isActive = isActive
        super.init()
        // A window that was due while an agent waited, for a user who stays here.
        services.onNobodyWaiting = { [weak self] in
            Task {
                try? await Task.sleep(for: Self.returnLimit)
                self?.welcome()
            }
        }
    }

    // MARK: Start

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The app has tabs of its own.
        NSWindow.allowsAutomaticWindowTabbing = false
        (NSApplication.shared as? MakiApplication)?.pasteRouter = services.pasteRouter
    }

    func applicationDidFinishLaunching(_ notification: Notification) { Task { await start() } }

    func start() async {
        await services.start()
        reception.isReady = true
        welcome()
    }

    func applicationDidBecomeActive(_ notification: Notification) { welcome() }

    private func welcome() {
        if reception.opensWindow(isActive: isActive(), waitingRequests: services.waitingRequests) { services.windows.show(.connections) }
    }

    /// A click in the Dock, or something that opens the app again, which may be `makisql`.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // macOS brings back a window that is in the Dock. What it calls visible includes the panel that asks about an agent.
        if services.windows.hasOpen { return true }
        reception.reopened()
        welcome()
        return false
    }

    /// Agents need the app also when it has no windows.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// The state of the windows has names of connections, which must not reach the disk (D7).
    func application(_ app: NSApplication, shouldSaveSecureApplicationState coder: NSCoder) -> Bool { false }
    func application(_ app: NSApplication, shouldRestoreSecureApplicationState coder: NSCoder) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: End

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isQuitting else { return .terminateCancel }
        let question = QuitQuestion(services)
        if let question, !services.lock.isContentHidden {
            guard services.question(question.notice) else {
                services.updater?.quitWasCancelled()
                return .terminateCancel
            }
        }
        isQuitting = true
        let mustUnlock = question != nil && services.lock.isContentHidden
        Task {
            // What would be lost has to be in sight before the user decides (LOCK-7).
            if mustUnlock, let question {
                let agrees = await services.lock.unlock() ? await question.notice.present() : false
                guard agrees else {
                    services.updater?.quitWasCancelled()
                    isQuitting = false
                    return sender.reply(toApplicationShouldTerminate: false)
                }
            }
            // Before anything closes, so that if it cannot begin the app is still there to say it (UPD-4).
            guard services.updater?.willQuit() ?? true else {
                isQuitting = false
                return sender.reply(toApplicationShouldTerminate: false)
            }
            // A server that is far away may take seconds to stop a statement, and the windows have nothing in them any more.
            sender.hide(nil)
            await services.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
