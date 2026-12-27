import AppKit
import DBCore
import DBStore
import Foundation
import Testing
@testable import DBAgent
@testable import DBApprovalUI

struct LockMachineTests {
    private static let events: [LockMachine.Event] = [.settingRead(isEnabled: true), .settingRead(isEnabled: false), .settingUnreadable("no"), .lockRequested,
                                                      .authenticated, .settingChanged(isEnabled: true), .settingChanged(isEnabled: false)]

    private func machine(_ events: LockMachine.Event...) -> LockMachine {
        var machine = LockMachine()
        for event in events { machine.handle(event) }
        return machine
    }

    @Test func theSettingDecidesHowItOpens() {
        #expect(machine().isLocked)
        #expect(machine(.settingRead(isEnabled: true)).state == .locked)
        #expect(machine(.settingRead(isEnabled: false)).state == .unlocked)
        #expect(machine(.settingUnreadable("no")).isLocked)
        #expect(machine(.settingUnreadable("no"), .settingRead(isEnabled: false)).state == .unlocked)
    }

    @Test func onlyAnAuthenticationUnlocks() {
        for start in [machine(.settingRead(isEnabled: true)), machine(.settingUnreadable("no")), machine()] {
            for event in Self.events where event != .authenticated {
                if start.state != .locked, case .settingRead = event { continue }
                var machine = start
                machine.handle(event)
                #expect(machine.isLocked, "\(start.state) → \(event)")
            }
        }
        #expect(machine(.settingRead(isEnabled: true), .authenticated).state == .unlocked)
        // Without knowing the setting, a finger proves nothing.
        #expect(machine(.authenticated).isLocked)
        #expect(machine(.settingUnreadable("no"), .authenticated).isLocked)
    }

    @Test func locksOnlyWhenItIsOn() {
        #expect(machine(.settingRead(isEnabled: false), .lockRequested).state == .unlocked)
        #expect(machine(.settingRead(isEnabled: false), .settingChanged(isEnabled: true)).state == .unlocked)
        #expect(machine(.settingRead(isEnabled: false), .settingChanged(isEnabled: true), .lockRequested).state == .locked)
        #expect(machine(.settingRead(isEnabled: true), .authenticated, .settingChanged(isEnabled: false), .lockRequested).state == .unlocked)
    }
}

/// The lock of the whole app (LOCK-1…LOCK-8).
@MainActor
struct LockTests {
    private let backend = SwitchableBackend()
    private let vault: ConnectionVault
    private let device = FakeDevice()
    private let clock = FakeClock()
    private let curtain = FakeCurtain()
    private let authenticator: BiometricAuthenticator
    private let broker = FakePending()
    /// The one of the system is shared with the other tests.
    private let workspace = NotificationCenter()
    private let foreground = FakeForeground()

    init() {
        vault = ConnectionVault(backend: backend)
        authenticator = device.authenticator()
    }

    private func makeLock(isEnabled: Bool? = true) async throws -> AppLock {
        if let isEnabled { try await vault.setSetting(Data("{\"isEnabled\":\(isEnabled)}".utf8), for: AppLock.settingKey) }
        let lock = AppLock(vault: vault, authenticator: authenticator,
                           curtain: curtain, time: clock.time, focus: foreground.focus, workspace: workspace)
        lock.connect(to: broker)
        await lock.start()
        lock.windowFrontChanged(true)
        lock.windowVisibilityChanged(true)
        await settle()
        return lock
    }

    private func answer(_ outcome: AuthenticationOutcome) async throws {
        await settle()
        await clock.advance(.milliseconds(600))
        try device.answer(outcome)
        await settle()
    }

    private func request(_ lock: AppLock, limit: TimeInterval = 60) async -> Task<DenialReason?, Never> {
        let expiresAt = clock.now.addingTimeInterval(limit)
        let task = Task { await lock.requestUnlock(for: makePeer(), expiresAt: expiresAt) }
        await settle()
        return task
    }

    @Test func aNewAppHasNoLock() async throws {
        let lock = try await makeLock(isEnabled: nil)
        #expect(!lock.isContentHidden && !lock.isEnabled && !curtain.isLowered)
        lock.lockNow()
        #expect(!lock.isContentHidden)
        #expect(await lock.unlock())
        #expect(device.methods.isEmpty)
    }

    @Test func opensLockedAndTheSensorWaitsForTheUser() async throws {
        let lock = try await makeLock()
        #expect(lock.isContentHidden && curtain.isLowered && !curtain.isFloating)
        await clock.advance(.seconds(10))
        #expect(device.methods.isEmpty)
        // The user brings the app to the front (LOCK-4).
        lock.appBecameActive()
        try await answer(.succeeded)
        #expect(!lock.isContentHidden)
        #expect(curtain.raiseCount == 1)
        #expect(lock.flow == nil)
    }

    @Test func leavingTheAppTurnsTheSensorOff() async throws {
        let lock = try await makeLock()
        lock.appBecameActive()
        await settle()
        await clock.advance(.seconds(1))
        #expect(device.isSensorOn)
        lock.appResignedActive()
        #expect(!device.isSensorOn && lock.flow == nil && lock.isContentHidden)
    }

    /// The window of a locked app can be behind others, and a click in it does not bring the app to the front by itself.
    @Test func theButtonBringsTheAppToTheFront() async throws {
        let lock = try await makeLock()
        lock.windowFrontChanged(false)
        lock.unlockChosen()
        #expect(foreground.requests == 1 && foreground.isActive)
        await settle()
        lock.windowFrontChanged(true)
        await clock.advance(.milliseconds(600))
        #expect(device.isSensorOn && !device.isInDialog)
        try device.answer(.succeeded)
        await settle()
        #expect(!lock.isContentHidden)
    }

    @Test func theButtonWorksWithoutTheFront() async throws {
        let lock = try await makeLock()
        foreground.allowsActivation = false
        lock.windowFrontChanged(false)
        lock.unlockChosen()
        await settle()
        await clock.advance(.milliseconds(600))
        #expect(device.isInDialog)
        try device.answer(.succeeded)
        await settle()
        #expect(!lock.isContentHidden)
    }

    /// The sensor also needs the keyboard in the window.
    @Test func comingToTheAppBringsTheWindowWithIt() async throws {
        let lock = try await makeLock()
        let before = curtain.lowerCount
        lock.appBecameActive()
        #expect(curtain.lowerCount == before + 1)
        try await answer(.succeeded)
        lock.appBecameActive()
        #expect(!curtain.isLowered)
    }

    @Test func aFailedAuthenticationStaysLocked() async throws {
        let lock = try await makeLock()
        lock.beginUnlocking()
        for outcome in [AuthenticationOutcome.rejected, .cancelled, .interrupted, .unavailable(.lockedOut)] {
            try await answer(outcome)
            #expect(lock.isContentHidden)
        }
        // The password is what is left, and it can fail too.
        #expect(lock.flow?.phase == .passwordOffered(.lockedOut))
        lock.flow?.usePassword()
        try await answer(.unavailable(.lockedOut))
        #expect(lock.isContentHidden)
        #expect(lock.flow?.phase == .ended(.unavailable(.lockedOut)))
        // Trying again works once the sensor does.
        lock.beginUnlocking()
        try await answer(.succeeded)
        #expect(!lock.isContentHidden)
    }

    @Test func sleepLocksBeforeTheNotificationReturns() async throws {
        let lock = try await makeLock()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            lock.beginUnlocking()
            try await answer(.succeeded)
            #expect(!lock.isContentHidden)
            workspace.post(name: name, object: nil)
            #expect(lock.isContentHidden && curtain.isLowered)
        }
    }

    @Test func lockingDeniesTheRequestsThatWait() async throws {
        let lock = try await makeLock(isEnabled: true)
        await settle()
        lock.beginUnlocking()
        try await answer(.succeeded)
        let before = await broker.denials.count
        lock.lockNow()
        await settle()
        #expect(await broker.denials.dropFirst(before) == [.appLocked])
        // Already locked: nothing new to deny.
        lock.lockNow()
        await settle()
        #expect(await broker.denials.count == before + 1)
    }

    // MARK: Setting

    @Test func changingTheLockNeedsAnAuthentication() async throws {
        let lock = try await makeLock(isEnabled: false)
        for (isEnabled, outcome) in [(true, AuthenticationOutcome.cancelled), (true, .succeeded), (false, .rejected), (false, .succeeded)] {
            let before = lock.isEnabled
            let change = Task { try await lock.setEnabled(isEnabled) }
            await settle()
            try device.answer(outcome)
            if outcome == .succeeded { try await change.value } else { await #expect(throws: AppLockError.notConfirmed) { try await change.value } }
            #expect(lock.isEnabled == (outcome == .succeeded ? isEnabled : before))
            let stored = try #require(try await vault.setting(AppLock.settingKey))
            #expect(String(decoding: stored, as: UTF8.self) == "{\"isEnabled\":\(lock.isEnabled)}")
        }
    }

    @Test func aLockThatNobodyCouldOpenIsNotTurnedOn() async throws {
        let lock = try await makeLock(isEnabled: false)
        device.problem = .notAvailable
        let change = Task { try await lock.setEnabled(true) }
        try await eventually("macOS asks for the password") { device.asking.first?.method == .password }
        try device.answer(.unavailable(.notAvailable))
        await #expect(throws: AppLockError.notConfirmed) { try await change.value }
        #expect(!lock.isEnabled)
    }

    @Test func aLockThatCannotBeSavedDoesNotChange() async throws {
        let lock = try await makeLock(isEnabled: false)
        backend.saveError.withLock { $0 = .accessDenied }
        let change = Task { try await lock.setEnabled(true) }
        await settle()
        try device.answer(.succeeded)
        await #expect(throws: AppLockError.self) { try await change.value }
        #expect(!lock.isEnabled)
    }

    @Test func itCannotBeTurnedOffWhileLocked() async throws {
        let lock = try await makeLock()
        await #expect(throws: AppLockError.notConfirmed) { try await lock.setEnabled(false) }
        #expect(device.methods.isEmpty && lock.isEnabled)
    }

    // MARK: Unknown state

    @Test func anUnreadableSettingStaysLocked() async throws {
        backend.loadError.withLock { $0 = .accessDenied }
        let lock = try await makeLock(isEnabled: nil)
        #expect(lock.isContentHidden && lock.problem != nil && curtain.isLowered)
        lock.beginUnlocking()
        await settle()
        #expect(device.methods.isEmpty && lock.isContentHidden)
        backend.loadError.withLock { $0 = nil }
        lock.beginUnlocking()
        try await eventually("it opens") { !lock.isContentHidden }
    }

    /// Each read may open a dialog of the Keychain, and closing it brings the app to the front.
    @Test func anUnreadableSettingIsReadAgainOnlyWhenTheUserAsks() async throws {
        backend.loadError.withLock { $0 = .accessDenied }
        let lock = try await makeLock(isEnabled: nil)
        let reads = backend.loadCount.withLock { $0 }
        for _ in 0..<3 {
            lock.appBecameActive()
            await settle()
        }
        let waiting = await request(lock)
        try await Task.sleep(for: .milliseconds(50))
        #expect(backend.loadCount.withLock { $0 } == reads)
        #expect(curtain.isFloating && lock.isContentHidden)
        backend.loadError.withLock { $0 = nil }
        lock.beginUnlocking()
        #expect(await waiting.value == nil)
        #expect(!lock.isContentHidden)
    }

    @Test func aDamagedSettingCountsAsOn() async throws {
        try await vault.setSetting(Data("?".utf8), for: AppLock.settingKey)
        let lock = try await makeLock(isEnabled: nil)
        #expect(lock.isContentHidden && lock.isEnabled && lock.problem == nil)
    }

    // MARK: Agents (LOCK-5)

    @Test func anUnlockedAppAnswersAtOnce() async throws {
        let lock = try await makeLock(isEnabled: false)
        #expect(await lock.requestUnlock(for: makePeer(), expiresAt: clock.now) == nil)
        #expect(await !lock.isLocked())
        #expect(!curtain.isLowered)
    }

    @Test func anAgentMakesTheWindowFloatWithItsNameOnly() async throws {
        let lock = try await makeLock()
        let waiting = await request(lock)
        #expect(curtain.isFloating)
        #expect(lock.requester?.name == "claude")
        #expect(await lock.isLocked())
        try await answer(.succeeded)
        #expect(await waiting.value == nil)
        #expect(!lock.isContentHidden && lock.requester == nil)
    }

    @Test func refusingLeavesTheAppLocked() async throws {
        let lock = try await makeLock()
        let waiting = await request(lock)
        await clock.advance(.seconds(1))
        #expect(device.isSensorOn)
        lock.cancelUnlocking()
        #expect(await waiting.value == .deniedByUser)
        #expect(!device.isSensorOn && lock.isContentHidden && !curtain.isFloating)
    }

    /// The broker asks for one request at a time, so each of them would bring the window back.
    @Test func refusingOnceRefusesEveryRequestThatWaits() async throws {
        let lock = try await makeLock()
        let harness = ApprovalHarness(), log = AuditLog()
        let broker = AgentBroker(connections: StubDirectory(connections: [makeConnection()]), policies: StubPolicies(), authority: harness.coordinator, lock: lock,
                                 sessions: NoServer(), dumps: StubDumps(), copies: .unused, audit: log)
        lock.connect(to: broker)
        let replies = (1...20).map { number in
            Task {
                do throws(AgentError) {
                    _ = try await broker.handle(.run(AgentJob(connection: "shop", operation: .query(statement: "SELECT \(number)"))), from: makePeer(), progress: { _, _ in })
                    return AgentErrorCode?.none
                } catch { return error.code }
            }
        }
        try await eventually("all wait") {
            guard case .status(let status) = try await broker.handle(.status, from: makePeer(), progress: { _, _ in }) else { return false }
            return status.pendingRequests == 20 && curtain.isFloating
        }
        lock.cancelUnlocking()
        for reply in replies { #expect(await reply.value == .appLocked) }
        try await eventually("the window goes back") { !curtain.isFloating }
        #expect(curtain.floatCount == 1 && lock.requester == nil)
        #expect(lock.isContentHidden && harness.presenter.shown.isEmpty)
        #expect(log.records.withLock { $0.map(\.outcome) } == Array(repeating: .denied(.appLocked), count: 20))
        // The next one is a new question.
        let later = await request(lock)
        #expect(curtain.isFloating)
        later.cancel()
        _ = await later.value
    }

    @Test func theUnlockExpiresAndCanBeCancelled() async throws {
        let lock = try await makeLock()
        let slow = await request(lock, limit: 20)
        await clock.advance(.seconds(21))
        #expect(await slow.value == .expired)
        #expect(!device.isSensorOn && lock.isContentHidden && !curtain.isFloating)
        let gone = await request(lock)
        gone.cancel()
        #expect(await gone.value == .requesterDisconnected)
        await settle()
        #expect(!device.isSensorOn && lock.isContentHidden && lock.requester == nil)
    }

    @Test func anAgentGetsAnAnswerWhenNobodyCanUnlock() async throws {
        device.problem = .notAvailable
        let lock = try await makeLock()
        let waiting = await request(lock)
        lock.flow?.usePassword()
        try await answer(.unavailable(.notAvailable))
        #expect(await waiting.value == .authenticationUnavailable)
        #expect(lock.isContentHidden)
    }

    @Test func thePasswordDialogSurvivesTheChangeOfApp() async throws {
        device.problem = .notAvailable
        let lock = try await makeLock()
        lock.appBecameActive()
        await settle()
        lock.flow?.usePassword()
        await settle()
        lock.appResignedActive()
        #expect(device.methods == [.password])
        try device.answer(.succeeded)
        await settle()
        #expect(!lock.isContentHidden)
    }

    @Test func oneUnlockServesEveryoneWhoWaits() async throws {
        let lock = try await makeLock()
        let first = await request(lock), second = await request(lock)
        let app = Task { await lock.unlock() }
        try await answer(.succeeded)
        #expect(await first.value == nil)
        #expect(await second.value == nil)
        #expect(await app.value)
        #expect(device.methods == [.biometrics])
    }
}
