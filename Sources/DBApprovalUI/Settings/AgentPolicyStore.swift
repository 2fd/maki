import DBAgent
import DBCore
import DBStore
import Foundation
import Observation
import os

public enum AgentPolicyError: Error, Sendable, Hashable {
    /// The user did not confirm it, or could not.
    case notConfirmed
    /// Something else changed the policy while the user was confirming.
    case changedMeanwhile
    /// A stricter policy applies until the app quits. A more permissive one does not.
    case notSaved(String)
}

extension AgentPolicyError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConfirmed: "Nothing was changed, because it was not confirmed."
        case .changedMeanwhile: "Another setting changed at the same time. Try again."
        case .notSaved(let reason): "The change could not be saved. \(reason)"
        }
    }
}

/// The rules for agents (SET-3), kept in the vault so that no other process can edit them. Making them more permissive asks
/// the user (SEC-2). Use one instance per process.
@MainActor @Observable
public final class AgentPolicyStore: AgentPolicyProviding {
    public static let timeoutRange: ClosedRange<TimeInterval> = 15...600
    public static let maximumRowsRange = 1...100_000
    static let settingKey = "agentPolicy"
    private static let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "policy")

    /// Fields that are missing, as in a vault of an older version, get their default.
    private struct Stored: Codable {
        var isPaused: Bool?
        var approvalTimeout: TimeInterval?
        var maximumRows: Int?
        var maximumResponseBytes: Int?
        var maximumQueueLength: Int?
        var approvalMethod: ApprovalMethod?
        var suggestedDuration: ApprovalDuration?
        var alarm: AgentAlarm?
    }

    /// Paused until the vault is read: agents get nothing on a guess.
    private static let closed = AgentPolicy(isPaused: true)

    public private(set) var policy = AgentPolicyStore.closed
    /// Why the app itself paused the access (D1-2). It goes away when the user turns the access on again.
    public private(set) var alarm: AgentAlarm?
    /// Why the policy could not be read. Agent access stays paused.
    public private(set) var loadProblem: String?

    @ObservationIgnored private let vault: ConnectionVault
    @ObservationIgnored private let authenticator: BiometricAuthenticator
    @ObservationIgnored private weak var pending: (any PendingApprovals)?
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var lastFailure: ContinuousClock.Instant?
    @ObservationIgnored private let retryInterval: Duration
    @ObservationIgnored private var saving: Task<Void, any Error>?

    public convenience init(vault: ConnectionVault, authenticator: BiometricAuthenticator) {
        self.init(vault: vault, authenticator: authenticator, retryInterval: .seconds(30))
    }

    init(vault: ConnectionVault, authenticator: BiometricAuthenticator, retryInterval: Duration) {
        self.vault = vault
        self.authenticator = authenticator
        self.retryInterval = retryInterval
    }

    /// Requests that wait are denied when agent access is paused (SEC-5).
    public func connect(to pending: some PendingApprovals) { self.pending = pending }

    /// Callers that arrive together share one read, and one dialog of the Keychain.
    public func load() async {
        guard !isLoaded else { return }
        let task = loading ?? Task { await read() }
        loading = task
        await task.value
        loading = nil
    }

    private func read() async {
        do {
            let data = try await vault.setting(Self.settingKey)
            policy = data.map(Self.decoded) ?? AgentPolicy()
            alarm = policy.isPaused ? data.flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }?.alarm : nil
            loadProblem = nil
            lastFailure = nil
            isLoaded = true
        } catch {
            loadProblem = error.localizedDescription
            lastFailure = .now
        }
    }

    /// After a failure it only tries again from time to time: any process can cause this call, and each try may open a dialog of
    /// the Keychain.
    public func currentPolicy() async -> AgentPolicy {
        if lastFailure.map({ ContinuousClock.now - $0 >= retryInterval }) ?? true { await load() }
        return policy
    }

    /// Applies a change, bringing each value into its range. A stricter policy applies at once, even if it cannot be saved.
    public func update(_ change: (inout AgentPolicy) -> Void) async throws(AgentPolicyError) {
        await load()
        if let loadProblem { throw .notSaved(loadProblem) }
        let old = policy
        var new = old
        change(&new)
        new = Self.inRange(new)
        guard new != old else { return }
        let isRelaxed = Self.isRelaxed(old, to: new), oldAlarm = alarm
        if isRelaxed {
            guard await authenticator.authorize(reason: "change what agents can do") else { throw .notConfirmed }
            // Also when it was paused already, and the user does not know about an alarm that just came.
            guard policy == old, alarm == oldAlarm else { throw .changedMeanwhile }
        }
        policy = new
        if !new.isPaused { alarm = nil }
        if new.isPaused, !old.isPaused { await pending?.denyPending(.agentAccessPaused) }
        do { try await save() } catch {
            if isRelaxed, policy == new { (policy, alarm) = (old, oldAlarm) }
            throw .notSaved(error.localizedDescription)
        }
    }

    public func pause(because alarm: AgentAlarm) async {
        await load()
        self.alarm = alarm
        let wasPaused = policy.isPaused
        policy.isPaused = true
        if !wasPaused { await pending?.denyPending(.agentAccessPaused) }
        // Without a policy that was read, saving would replace the one that nobody could read. It is paused all the same.
        guard loadProblem == nil else { return }
        do { try await save() } catch {
            Self.logger.fault("Agent access is paused only until the app quits, because it could not be saved (\(String(describing: type(of: error)), privacy: .public))")
        }
    }

    /// Asks the user to confirm something that gives more power to agents (SEC-2).
    public func authorize(reason: String) async -> Bool {
        await authenticator.authorize(reason: reason)
    }

    /// For `ConnectionRepository`, which asks before raising the access of a connection.
    public var accessAuthorizer: AgentAccessAuthorizer {
        { [weak self] increase in await self?.authorize(reason: increase.authenticationReason) ?? false }
    }

    /// `nil` when Touch ID can be used now.
    var biometryProblem: BiometryProblem? { authenticator.biometryProblem }

    // MARK: -

    /// One at a time and always the latest, so that the vault ends with what is in memory.
    private func save() async throws {
        let previous = saving
        let task = Task { [vault] in
            _ = await previous?.result
            let data = try JSONEncoder().encode(Self.stored(policy, alarm))
            try await vault.setSetting(data, for: Self.settingKey)
        }
        saving = task
        try await task.value
    }

    /// Whether anything lets agents do more, or makes an approval easier.
    static func isRelaxed(_ old: AgentPolicy, to new: AgentPolicy) -> Bool {
        (old.isPaused && !new.isPaused) || new.approvalTimeout > old.approvalTimeout
            || new.maximumRows > old.maximumRows || new.maximumResponseBytes > old.maximumResponseBytes || new.maximumQueueLength > old.maximumQueueLength
            || (old.approvalMethod == .touchID && new.approvalMethod != .touchID) || new.suggestedDuration > old.suggestedDuration
    }

    private static func inRange(_ policy: AgentPolicy) -> AgentPolicy {
        var policy = policy
        policy.approvalTimeout = policy.approvalTimeout.isFinite
            ? min(max(policy.approvalTimeout, timeoutRange.lowerBound), timeoutRange.upperBound) : AgentPolicy().approvalTimeout
        policy.maximumRows = min(max(policy.maximumRows, maximumRowsRange.lowerBound), maximumRowsRange.upperBound)
        return policy
    }

    private static func stored(_ policy: AgentPolicy, _ alarm: AgentAlarm?) -> Stored {
        Stored(isPaused: policy.isPaused, approvalTimeout: policy.approvalTimeout,
               maximumRows: policy.maximumRows, maximumResponseBytes: policy.maximumResponseBytes, maximumQueueLength: policy.maximumQueueLength,
               approvalMethod: policy.approvalMethod, suggestedDuration: policy.suggestedDuration, alarm: alarm)
    }

    /// A value that cannot be read pauses the access. The user can turn it on again.
    private static func decoded(_ data: Data) -> AgentPolicy {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return AgentPolicy(isPaused: true) }
        let standard = AgentPolicy()
        return inRange(AgentPolicy(
            isPaused: stored.isPaused ?? standard.isPaused, approvalTimeout: stored.approvalTimeout ?? standard.approvalTimeout,
            maximumRows: stored.maximumRows ?? standard.maximumRows,
            maximumResponseBytes: stored.maximumResponseBytes ?? standard.maximumResponseBytes,
            maximumQueueLength: stored.maximumQueueLength ?? standard.maximumQueueLength,
            approvalMethod: stored.approvalMethod ?? standard.approvalMethod, suggestedDuration: stored.suggestedDuration ?? standard.suggestedDuration))
    }
}
