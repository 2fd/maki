import AppKit
import DBAgent
import DBCore
import DBStore
import Foundation
import Observation

public enum AppLockError: Error, Sendable, Hashable {
    /// The user did not confirm it, or could not.
    case notConfirmed
    case notSaved(String)
}

extension AppLockError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConfirmed: "The lock was not changed, because it was not confirmed."
        case .notSaved(let reason): "The lock could not be saved. \(reason)"
        }
    }
}

/// Hides everything and shows only the lock window (LOCK-3).
@MainActor
protocol LockCurtain: AnyObject {
    /// Hides at once: the Mac may be about to sleep. Called again when something about the window changes.
    /// - Parameter isFloating: over the other apps, because an agent waits.
    func lower(for lock: AppLock, isFloating: Bool)
    /// Brings everything back as it was.
    func raise()
}

/// The only owner of the locked state of the app (LOCK-1…LOCK-8). Use one instance per process, and call `start()` before the
/// first window opens.
@MainActor @Observable
public final class AppLock: AppLockGate {
    private struct Setting: Codable { var isEnabled: Bool }
    private struct Waiter {
        let requester: Requester?
        let continuation: CheckedContinuation<DenialReason?, Never>
        let timer: Task<Void, Never>
    }

    static let settingKey = "appLock"

    private var machine = LockMachine()
    /// The authentication in the lock window. `nil` until someone wants to unlock.
    private(set) var flow: AuthenticationFlow?
    /// The process that wants something while the app is locked. Nothing else about its request can be shown (LOCK-5).
    private(set) var requester: Requester?

    @ObservationIgnored private let vault: ConnectionVault
    @ObservationIgnored private let policies: any AgentPolicyProviding
    @ObservationIgnored private let authenticator: BiometricAuthenticator
    @ObservationIgnored private let curtain: any LockCurtain
    @ObservationIgnored private let focus: FocusKeeper
    @ObservationIgnored private let time: Timekeeper
    @ObservationIgnored private let workspace: NotificationCenter
    @ObservationIgnored private weak var pending: (any PendingApprovals)?
    @ObservationIgnored private var waiters: [Int: Waiter] = [:]
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var lastID = 0
    @ObservationIgnored private var isWindowVisible = false
    @ObservationIgnored private var isWindowInFront = false
    @ObservationIgnored private var isAppActive = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    public convenience init(vault: ConnectionVault, policies: any AgentPolicyProviding, authenticator: BiometricAuthenticator) {
        self.init(vault: vault, policies: policies, authenticator: authenticator, curtain: WindowCurtain(), time: .system)
    }

    init(vault: ConnectionVault, policies: any AgentPolicyProviding, authenticator: BiometricAuthenticator, curtain: any LockCurtain, time: Timekeeper,
         focus: FocusKeeper = .shared, workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.vault = vault
        self.policies = policies
        self.authenticator = authenticator
        self.curtain = curtain
        self.focus = focus
        self.time = time
        self.workspace = workspace
    }

    // MARK: State

    /// True while the content must stay hidden and every command but Unlock and Quit disabled (LOCK-3).
    public var isContentHidden: Bool { machine.isLocked }
    /// "Lock with Touch ID" is on (LOCK-1).
    public var isEnabled: Bool { machine.isEnabled }
    /// Why the vault could not be read, so it is not known whether the app has a lock. `nil` when it could.
    public var problem: String? { if case .unreadable(let problem) = machine.state { problem } else { nil } }

    /// Requests that wait for approval are denied when the app locks (LOCK-6).
    public func connect(to pending: some PendingApprovals) { self.pending = pending }

    /// Reads the setting, locks if it is on, and follows the sleep of the Mac and the changes of app.
    public func start() async {
        if observers.isEmpty {
            isAppActive = focus.isActive
            observe()
        }
        await load()
        if isAppActive { appBecameActive() }
    }

    /// Does nothing if the lock is off.
    public func lockNow() { send(.lockRequested) }

    /// Shows the lock window and waits. Returns whether the content can be seen, at once if it already could.
    @discardableResult
    public func unlock() async -> Bool { await wait(for: nil, expiresAt: nil) == nil }

    /// Turning it on also asks, so that nobody ends up outside (LOCK-1).
    public func setEnabled(_ isEnabled: Bool) async throws(AppLockError) {
        guard !machine.isLocked else { throw .notConfirmed }
        guard isEnabled != machine.isEnabled else { return }
        let allowsPassword = await policies.currentPolicy().allowsPasswordFallback
        let isConfirmed = await authenticator.authorize(reason: isEnabled ? "turn on its lock" : "turn off its lock", allowsPassword: allowsPassword)
        // It may have locked while the dialog was open.
        guard isConfirmed, !machine.isLocked else { throw .notConfirmed }
        do { try await vault.setSetting(try JSONEncoder().encode(Setting(isEnabled: isEnabled)), for: Self.settingKey) } catch {
            throw .notSaved(error.localizedDescription)
        }
        send(.settingChanged(isEnabled: isEnabled))
    }

    // MARK: AppLockGate

    public func isLocked() async -> Bool { machine.isLocked }

    public func requestUnlock(for peer: PeerIdentity, expiresAt: Date) async -> DenialReason? {
        await wait(for: Requester(peer), expiresAt: expiresAt)
    }

    // MARK: Lock window

    /// The button of the window. The sensor in it only works in the app that is in front, and the click may come from behind another one.
    func unlockChosen() {
        focus.activate()
        beginUnlocking()
    }

    /// Only for an action of the user, because it reads again a vault that could not be read, and each try may open a dialog of the
    /// Keychain.
    func beginUnlocking() {
        if problem != nil {
            Task {
                await load()
                if machine.state == .locked { beginUnlocking() }
            }
            return
        }
        // One that ended without unlocking gets another chance.
        if case .ended = flow?.phase { flow = nil }
        guard machine.state == .locked, flow == nil else { return }
        Task { [weak self, policies] in
            let allowsPassword = await policies.currentPolicy().allowsPasswordFallback
            guard let self, machine.state == .locked, flow == nil else { return }
            let flow = AuthenticationFlow(authenticator: authenticator, time: time, reason: "unlock its windows", allowsPassword: allowsPassword) { [weak self] in
                self?.authenticationEnded($0)
            }
            flow.comeToFront = { [focus] in focus.activate() }
            flow.frontChanged(isWindowInFront)
            self.flow = flow
            if isWindowVisible { flow.appeared() }
        }
    }

    /// Esc, or the button to refuse. Without an agent waiting it only turns the sensor off.
    func cancelUnlocking() {
        endFlow()
        guard requester != nil, let pending else { return resolveAll(.deniedByUser) }
        // The broker asks for one request at a time. Refusing only this one would bring the window back for each of the others.
        Task {
            await pending.denyPending(.deniedByUser)
            resolveAll(.deniedByUser)
        }
    }

    func windowVisibilityChanged(_ isVisible: Bool) {
        isWindowVisible = isVisible
        if isVisible { flow?.appeared() } else { flow?.disappeared() }
    }

    func windowFrontChanged(_ isInFront: Bool) {
        isWindowInFront = isInFront
        flow?.frontChanged(isInFront)
    }

    func appBecameActive() {
        isAppActive = true
        // The sensor needs the keyboard in the window.
        if machine.isLocked, machine.state != .unknown { curtain.lower(for: self, isFloating: requester != nil) }
        // Not when the Mac wakes up, but when the user comes to the app (LOCK-4).
        if machine.state == .locked { beginUnlocking() }
    }

    /// The sensor only stays on behind other apps if an agent waits for it. The dialogs of macOS also take the front.
    func appResignedActive() {
        isAppActive = false
        if flow?.hasDialog == true { return }
        if waiters.isEmpty { endFlow() }
    }

    // MARK: -

    private func send(_ event: LockMachine.Event) {
        let wasLocked = machine.isLocked
        machine.handle(event)
        switch machine.state {
        case .unknown: break
        case .unlocked:
            endFlow()
            if wasLocked { curtain.raise() }
            resolveAll(nil)
        case .locked, .unreadable:
            curtain.lower(for: self, isFloating: requester != nil)
            guard !wasLocked else { return }
            Task { [weak pending] in await pending?.denyPending(.appLocked) }
        }
    }

    /// Callers that arrive together share one read, and one dialog of the Keychain.
    private func load() async {
        guard machine.state == .unknown || problem != nil else { return }
        let task = loading ?? Task { await readSetting() }
        loading = task
        await task.value
        loading = nil
    }

    private func readSetting() async {
        do {
            let stored = try await vault.setting(Self.settingKey)
            // A value that this version cannot read was not written to say that there is no lock.
            send(.settingRead(isEnabled: try stored.map { try JSONDecoder().decode(Setting.self, from: $0).isEnabled } ?? false))
        } catch is DecodingError {
            send(.settingRead(isEnabled: true))
        } catch {
            send(.settingUnreadable(error.localizedDescription))
        }
    }

    private func authenticationEnded(_ ending: SensorMachine.Ending) {
        switch ending {
        case .authenticated: send(.authenticated)
        // The window goes on showing why.
        case .unavailable: resolveAll(.authenticationUnavailable)
        case .stopped: break
        }
    }

    private func endFlow() {
        flow?.stop()
        flow = nil
    }

    private func wait(for requester: Requester?, expiresAt: Date?) async -> DenialReason? {
        if machine.state == .unknown { await load() }
        guard machine.isLocked else { return nil }
        lastID += 1
        let id = lastID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .requesterDisconnected) }
                let timer = Task { [weak self, time] in
                    guard let expiresAt else { return }
                    while time.now() < expiresAt {
                        guard (try? await time.sleep(.seconds(min(1, expiresAt.timeIntervalSince(time.now()))))) != nil else { return }
                    }
                    self?.resolve(id, .expired)
                }
                waiters[id] = Waiter(requester: requester, continuation: continuation, timer: timer)
                waitersChanged()
                if machine.state == .locked { beginUnlocking() }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id, .requesterDisconnected) }
        }
    }

    private func resolveAll(_ reason: DenialReason?) { for id in waiters.keys.sorted() { resolve(id, reason) } }

    private func resolve(_ id: Int, _ reason: DenialReason?) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timer.cancel()
        waiter.continuation.resume(returning: reason)
        waitersChanged()
        if waiters.isEmpty, reason != nil, !isAppActive { endFlow() }
    }

    private func waitersChanged() {
        requester = waiters.sorted { $0.key < $1.key }.lazy.compactMap(\.value.requester).first
        if machine.isLocked { curtain.lower(for: self, isFloating: requester != nil) }
    }

    private func observe() {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in onMain { self?.lockNow() } })
        }
        for (name, action) in [(NSApplication.didBecomeActiveNotification, AppLock.appBecameActive),
                               (NSApplication.didResignActiveNotification, AppLock.appResignedActive)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                onMain { if let self { action(self)() } }
            })
        }
    }
}

/// Runs before it returns, so that a window is hidden before the Mac sleeps (LOCK-2). AppKit posts on the main thread; the
/// rest is in case it does not.
private func onMain(_ body: @MainActor () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(body) } else { DispatchQueue.main.sync(execute: body) }
}
