import AppKit
import DBCore
import DBStore
import Testing
@testable import DBApp

/// When the connections window opens by itself (CLI-5).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ReceptionTests {
    /// The user, as the delegate sees them.
    @MainActor
    private final class User { var isInFront = false }

    private func launch(_ app: AppFixture, _ user: User) async -> AppDelegate {
        let delegate = AppDelegate(services: app.services) { user.isInFront }
        await delegate.start()
        return delegate
    }

    private func reopen(_ delegate: AppDelegate) -> Bool { delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false) }
    private func activate(_ delegate: AppDelegate) { delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification)) }

    @Test func opensTheFirstWindowForTheUser() async throws {
        let app = try await AppFixture(), user = User()
        user.isInFront = true
        let delegate = await launch(app, user)
        #expect(app.services.windows.waiting == [.connections])
        // Only once: a user that closed it does not want it at each change of app.
        app.services.windows.close(.connections)
        activate(delegate)
        #expect(app.services.windows.waiting.isEmpty)
    }

    /// The second `open -g` of two `makisql` at the same time arrives as this event, in an app that nobody looks at.
    @Test func theToolOpensNothing() async throws {
        let app = try await AppFixture(), user = User(), delegate = await launch(app, user)
        #expect(!reopen(delegate) && !reopen(delegate))
        #expect(app.services.windows.waiting.isEmpty)
        // When the user comes, there is a window.
        user.isInFront = true
        activate(delegate)
        #expect(app.services.windows.waiting == [.connections])
    }

    @Test(arguments: [true, false]) func aClickInTheDockOpensIt(isActivatedFirst: Bool) async throws {
        let app = try await AppFixture(), user = User()
        user.isInFront = true
        let delegate = await launch(app, user)
        app.services.windows.close(.connections)
        user.isInFront = isActivatedFirst
        if isActivatedFirst { activate(delegate) }
        #expect(app.services.windows.waiting.isEmpty)
        #expect(!reopen(delegate))
        if !isActivatedFirst {
            #expect(app.services.windows.waiting.isEmpty)
            user.isInFront = true
            activate(delegate)
        }
        #expect(app.services.windows.waiting == [.connections])
    }

    @Test func beforeTheVaultIsReadItWaits() async throws {
        let app = try await AppFixture(), delegate = AppDelegate(services: app.services) { true }
        #expect(!reopen(delegate))
        #expect(app.services.windows.waiting.isEmpty)
        await delegate.start()
        #expect(app.services.windows.waiting == [.connections])
    }

    /// The new window would take the keyboard from the panel, and its sensor would stop.
    @Test func nothingOpensWhileAnAgentWaits() {
        var reception = Reception()
        reception.isReady = true
        func opens(isActive: Bool = true, waiting: Int = 0) -> Bool { reception.opensWindow(isActive: isActive, waitingRequests: waiting) }
        #expect(!opens(waiting: 1))
        #expect(!opens(isActive: false))
        #expect(opens())
        #expect(!opens())
        reception.reopened()
        #expect(!opens(waiting: 2))
        #expect(opens())
    }

    @Test func aClickInTheDockDoesNotCoverTheQuestionOfAnAgent() async throws {
        let app = try await AppFixture([makeConnection()]), user = User(), delegate = await launch(app, user)
        app.presenter.isUserAway = true
        let request = app.ask("SELECT 1", on: "shop")
        try await eventually("the agent waits") { app.services.waitingRequests == 1 }
        user.isInFront = true
        #expect(!reopen(delegate))
        activate(delegate)
        #expect(app.services.windows.waiting.isEmpty)
        request.cancel()
        // It comes after the answer, without another click.
        try await eventually("the window opens") { app.services.windows.waiting == [.connections] }
        #expect(app.services.waitingRequests == 0)
        await app.services.stop()
    }

    /// The answer took the user back to the terminal, where the agent works.
    @Test func afterAnAnswerNothingOpensBehindAnotherApp() async throws {
        let app = try await AppFixture([makeConnection()]), user = User(), delegate = await launch(app, user)
        app.presenter.isUserAway = true
        let request = app.ask("SELECT 1", on: "shop")
        try await eventually("the agent waits") { app.services.waitingRequests == 1 }
        user.isInFront = true
        activate(delegate)
        request.cancel()
        try await eventually("nobody waits") { app.services.waitingRequests == 0 }
        user.isInFront = false
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(app.services.windows.waiting.isEmpty)
        await app.services.stop()
    }

    @Test func anOpenWindowIsLeftToMacOS() async throws {
        let app = try await AppFixture(), user = User(), delegate = await launch(app, user), window = NSWindow()
        window.isReleasedWhenClosed = false
        app.services.windows.attach(window, as: .activity)
        #expect(reopen(delegate) && app.services.windows.waiting.isEmpty)
    }

    /// Each try may open a dialog of the Keychain.
    @Test func aRefusedVaultIsReadOnce() async throws {
        let app = try await AppFixture(vaultError: .accessDenied)
        await app.services.start()
        #expect(app.vault.reads == 1 && app.services.lock.problem != nil && app.curtain.isLowered)
        #expect(app.services.policies.policy.isPaused)
    }

    @Test func aReadableVaultGivesThePolicy() async throws {
        let app = try await AppFixture([makeConnection()])
        await app.services.start()
        #expect(app.services.lock.problem == nil && !app.services.policies.policy.isPaused && app.vault.reads == 1)
    }
}
