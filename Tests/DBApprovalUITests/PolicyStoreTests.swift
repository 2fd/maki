import DBAgent
import DBCore
import DBStore
import Foundation
import Synchronization
import Testing
@testable import DBApprovalUI

/// A Keychain whose failures the test decides.
final class SwitchableBackend: VaultBackend {
    private let memory = InMemoryVaultBackend()
    let loadError = Mutex<VaultError?>(nil)
    let saveError = Mutex<VaultError?>(nil)
    let loadCount = Mutex(0)

    func load() throws -> Data? {
        loadCount.withLock { $0 += 1 }
        if let error = loadError.withLock({ $0 }) { throw error }
        return memory.load()
    }
    func save(_ data: Data) throws {
        if let error = saveError.withLock({ $0 }) { throw error }
        memory.save(data)
    }
}

/// The rules for agents, and who may relax them (SEC-2, SEC-5).
@MainActor
struct PolicyStoreTests {
    private let backend = SwitchableBackend()
    private let device = FakeDevice()
    private let store: AgentPolicyStore

    init() { store = AgentPolicyStore(vault: ConnectionVault(backend: backend), authenticator: device.authenticator()) }

    /// What another run of the app would read.
    private func stored() async -> AgentPolicy {
        await AgentPolicyStore(vault: ConnectionVault(backend: backend), authenticator: device.authenticator()).currentPolicy()
    }

    private func write(_ json: String) async throws { try await ConnectionVault(backend: backend).setSetting(Data(json.utf8), for: AgentPolicyStore.settingKey) }

    /// Starts a change and answers the question of macOS, if there is one.
    private func update(answering outcome: AuthenticationOutcome?, _ change: @escaping @MainActor (inout AgentPolicy) -> Void) async throws {
        let task = Task { try await store.update { change(&$0) } }
        if let outcome {
            try await eventually("macOS asks") { !device.asking.isEmpty }
            try device.answer(outcome)
        }
        try await task.value
    }

    @Test func startsWithTheDefaults() async {
        #expect(await store.currentPolicy() == AgentPolicy())
        #expect(store.loadProblem == nil)
    }

    @Test func isPausedUntilItIsRead() { #expect(store.policy.isPaused) }

    @Test func stricterChangesDoNotAsk() async throws {
        try await update(answering: nil) {
            $0.isPaused = true
            $0.approvalTimeout = 30
            $0.maximumRows = 100
        }
        let expected = AgentPolicy(isPaused: true, approvalTimeout: 30, maximumRows: 100)
        #expect(store.policy == expected)
        #expect(await stored() == expected)
        #expect(device.methods.isEmpty)
    }

    @Test(arguments: [
        { $0.isPaused = false }, { $0.approvalTimeout = 60 }, { $0.maximumRows = 101 },
        { $0.maximumResponseBytes += 1 }, { $0.maximumQueueLength += 1 }, { $0.approvalMethod = .button }, { $0.suggestedDuration = .minutes15 },
        // One step back does not pay for one step forward.
        { ($0.maximumRows, $0.approvalTimeout) = (50, 31) },
    ] as [@MainActor @Sendable (inout AgentPolicy) -> Void])
    func relaxingAsksFirst(_ change: @escaping @MainActor @Sendable (inout AgentPolicy) -> Void) async throws {
        try await write(#"{"isPaused":true,"approvalTimeout":30,"maximumRows":100}"#)
        let strict = await store.currentPolicy()
        var relaxed = strict
        change(&relaxed)
        for outcome in [AuthenticationOutcome.cancelled, .rejected] {
            await #expect(throws: AgentPolicyError.notConfirmed) { try await update(answering: outcome, change) }
            #expect(store.policy == strict)
        }
        #expect(await stored() == strict)
        try await update(answering: .succeeded, change)
        #expect(store.policy == relaxed)
        #expect(await stored() == relaxed)
    }

    @Test func goingBackToTouchIDDoesNotAsk() async throws {
        try await write(#"{"approvalMethod":"button","suggestedDuration":"untilQuit"}"#)
        #expect(await store.currentPolicy() == AgentPolicy(approvalMethod: .button, suggestedDuration: .untilQuit))
        try await update(answering: nil) { ($0.approvalMethod, $0.suggestedDuration) = (.touchID, .hour1) }
        #expect(await stored() == AgentPolicy(suggestedDuration: .hour1) && device.methods.isEmpty)
    }

    /// A way to approve that this version does not know is no way at all.
    @Test func anUnknownMethodPauses() async throws {
        try await write(#"{"approvalMethod":"telepathy"}"#)
        #expect(await store.currentPolicy() == AgentPolicy(isPaused: true))
    }

    /// An option of the versions before 0.3, which Touch ID or the button replaced.
    @Test func theOldOptionOfThePasswordIsIgnored() async throws {
        try await write(#"{"allowsPasswordFallback":false,"maximumRows":100}"#)
        #expect(await store.currentPolicy() == AgentPolicy(maximumRows: 100))
    }

    /// Without the sensor, turning it off for good still needs the user.
    @Test func withoutTouchIDThePasswordRelaxes() async throws {
        device.problem = .notAvailable
        try await update(answering: .succeeded) { $0.approvalMethod = .button }
        #expect(device.methods == [.password] && store.policy.approvalMethod == .button)
    }

    @Test func pausingWhileMacOSAsksWins() async throws {
        await store.load()
        let relaxing = Task { try await store.update { $0.maximumRows = 50_000 } }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        try await store.update { $0.isPaused = true }
        try device.answer(.succeeded)
        await #expect(throws: AgentPolicyError.changedMeanwhile) { try await relaxing.value }
        #expect(store.policy == AgentPolicy(isPaused: true))
        #expect(await stored() == AgentPolicy(isPaused: true))
    }

    @Test func pausingDeniesWhatWaits() async throws {
        let broker = FakePending()
        store.connect(to: broker)
        try await store.update { $0.maximumRows = 10 }
        #expect(await broker.denials.isEmpty)
        try await store.update { $0.isPaused = true }
        #expect(await broker.denials == [.agentAccessPaused])
    }

    @Test func aPauseThatCannotBeSavedStillPauses() async throws {
        await store.load()
        backend.saveError.withLock { $0 = .accessDenied }
        await #expect(throws: AgentPolicyError.self) { try await store.update { $0.isPaused = true } }
        #expect(store.policy.isPaused)
        await #expect(throws: AgentPolicyError.self) { try await update(answering: .succeeded) { $0.isPaused = false } }
        #expect(store.policy.isPaused)
    }

    @Test func anUnreadableVaultPausesUntilItCanBeRead() async throws {
        backend.loadError.withLock { $0 = .accessDenied }
        #expect(await store.currentPolicy().isPaused)
        #expect(store.loadProblem != nil)
        await #expect(throws: AgentPolicyError.self) { try await store.update { $0.isPaused = false } }
        #expect(device.methods.isEmpty)
        backend.loadError.withLock { $0 = nil }
        await store.load()
        #expect(await store.currentPolicy() == AgentPolicy())
        #expect(store.loadProblem == nil)
    }

    /// Each read may open a dialog of the Keychain, and any process can ask for the policy through the socket.
    @Test func agentsCannotMakeTheKeychainAskOverAndOver() async throws {
        backend.loadError.withLock { $0 = .accessDenied }
        async let together = [store.currentPolicy(), store.currentPolicy(), store.currentPolicy()]
        #expect(await together.allSatisfy(\.isPaused))
        for _ in 0..<5 { _ = await store.currentPolicy() }
        #expect(backend.loadCount.withLock { $0 } == 1)
        // It recovers by itself once some time passed.
        let patient = AgentPolicyStore(vault: ConnectionVault(backend: backend), authenticator: device.authenticator(), retryInterval: .zero)
        #expect(await patient.currentPolicy().isPaused)
        backend.loadError.withLock { $0 = nil }
        #expect(await patient.currentPolicy() == AgentPolicy())
    }

    @Test func storedValuesAreCheckedWhenTheyAreRead() async throws {
        try await write("not JSON")
        #expect(await stored() == AgentPolicy(isPaused: true))
        try await write(#"{"approvalTimeout":1e9,"maximumRows":-4,"fromTheFuture":[1]}"#)
        let policy = await stored()
        #expect(policy.approvalTimeout == AgentPolicyStore.timeoutRange.upperBound)
        #expect(policy.maximumRows == 1)
        #expect(!policy.isPaused)
    }

    @Test func valuesOutOfRangeAreBroughtIn() async throws {
        try await update(answering: nil) { ($0.approvalTimeout, $0.maximumRows) = (.nan, 0) }
        #expect(store.policy.approvalTimeout == AgentPolicy().approvalTimeout)
        #expect(store.policy.maximumRows == 1)
    }

    /// The repository of connections asks through the same rules.
    @Test func raisingTheAccessOfAConnectionAsks() async throws {
        let repository = ConnectionRepository(vault: ConnectionVault(backend: backend), authorizer: store.accessAuthorizer)
        var connection = try await repository.add(makeConnection())
        connection.agentAccess = .readWrite
        let refused = Task { try await repository.update(connection) }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        #expect(device.asking.first?.reason == "change the CLI mode (read: ask, update: ask, delete: ask) in “Shop”")
        try device.answer(.cancelled)
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await refused.value }
        let confirmed = Task { try await repository.update(connection) }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        try device.answer(.succeeded)
        #expect(try await confirmed.value.agentAccess == .readWrite)
    }

    // MARK: Settings screen

    private func settings() throws -> AgentSettingsModel {
        let defaults = try #require(UserDefaults(suiteName: "approval-ui-\(UUID().uuidString)"))
        return AgentSettingsModel(store: store, tool: CommandLineTool(executable: URL(filePath: "/nowhere/makisql")), home: URL(filePath: "/nowhere"), otherFolders: [], defaults: defaults)
    }

    /// It turns itself off, and back on with the sensor. What the user chose stays.
    @Test func theSwitchOfTouchIDFollowsTheSensor() async throws {
        let model = try settings()
        device.problem = .notAvailable
        await model.load()
        #expect(!model.approvesWithTouchID && model.touchIDProblem == .notAvailable && model.policy.approvalMethod == .touchID)
        device.problem = nil
        model.lookAtTouchID()
        #expect(model.approvesWithTouchID && model.touchIDProblem == nil)
        // It is still there: only the password can unlock it.
        device.problem = .lockedOut
        model.lookAtTouchID()
        #expect(model.approvesWithTouchID && model.touchIDProblem == nil)
        device.problem = nil
        let change = Task { await model.setApprovesWithTouchID(false) }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        try device.answer(.succeeded)
        await change.value
        #expect(!model.approvesWithTouchID && model.touchIDProblem == nil && model.policyProblem == nil)
        await model.setApprovesWithTouchID(true)
        #expect(model.approvesWithTouchID)
    }

    @Test func aRefusalIsShown() async throws {
        let model = try settings()
        await model.load()
        let change = Task { await model.change(.approval) { $0.maximumRows = 100_000 } }
        try await eventually("macOS asks") { !device.asking.isEmpty }
        #expect(model.isChangingPolicy)
        try device.answer(.cancelled)
        await change.value
        #expect(!model.isChangingPolicy)
        #expect(model.policyProblem?.text == AgentPolicyError.notConfirmed.localizedDescription)
        #expect(model.policy.maximumRows == 10_000)
    }
}
