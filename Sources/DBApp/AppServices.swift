import AppKit
import DBAgent
import DBApprovalUI
import DBConnectionsUI
import DBCore
import DBDump
import DBStore
import DBWorkspaceUI
import Observation

/// Everything the app is made of. There is one of each per process: only one vault may read the Keychain (BLD-5), and only one
/// authenticator may use the sensor.
@MainActor
final class AppServices {
    /// What is outside of the process. `live` has the real one.
    struct Surroundings {
        var vault: any VaultBackend
        var sessions: any SessionProviding
        /// macOS does not end the `ssh` processes with the app.
        var closeTunnels: () -> Void
        var authenticator: BiometricAuthenticator
        /// History, saved queries, drafts, the last schemas, the agent socket, and the copies of the files that are restored.
        var folder: URL
        var defaults: UserDefaults
        /// The CLI inside the app bundle.
        var commandLineTool: URL
        /// How long quitting waits for a server to say that it stopped. MySQL may take longer to undo a change, but by then it knows.
        var patience = Duration.seconds(5)
        /// `nil` when this channel has none (UPD-9).
        var updates: Updater.Surroundings?
        var panels = Panels()
    }

    /// What may put a window on the screen by itself. Tests bring others.
    struct Panels {
        var lock: @MainActor (ConnectionVault, BiometricAuthenticator) -> AppLock = { AppLock(vault: $0, authenticator: $1) }
        var approvals: @MainActor (AgentPolicyStore, BiometricAuthenticator) -> ApprovalCoordinator = { ApprovalCoordinator(authenticator: $1, policies: $0) }
        var saveLocation: any SaveLocationChooser = SavePanel()
        var restoreFiles: any RestoreFileChooser = OpenPanel()
        /// Says something that cannot wait until the user looks for it.
        var notice: @MainActor (Notice) async -> Bool = { await $0.present() }
        /// Asks before quitting. It blocks, as macOS wants there.
        var question: @MainActor (Notice) -> Bool = { $0.runModal() }
    }

    let settings: AppSettings
    let lock: AppLock
    let policies: AgentPolicyStore
    let connections: ConnectionsModel
    let workspaces: Workspaces
    let agents: AgentService
    let agentSettings: AgentSettingsModel
    let activity: AgentActivityModel
    let windows: Windows
    let pasteRouter: PasteRouter
    let approvedRequests: ApprovedRequests
    let updater: Updater?
    let question: @MainActor (Notice) -> Bool
    /// Agents that wait for an answer of the user now.
    private(set) var waitingRequests = 0
    /// The last of them has an answer, or left.
    var onNobodyWaiting: (() -> Void)?

    private let repository: ConnectionRepository
    private let history: HistoryStore
    private let sessions: SessionRegistry
    private let closeTunnels: () -> Void
    private let patience: Duration
    private let notice: @MainActor (Notice) async -> Bool
    /// The coordinator, the policies, the lock and the approved requests only hold it weakly.
    private let broker: AgentBroker

    init(_ surroundings: Surroundings) {
        let sessions = SessionRegistry(surroundings.sessions, patience: surroundings.patience), authenticator = surroundings.authenticator
        let vault = ConnectionVault(backend: surroundings.vault)
        let database = surroundings.folder.appending(path: StoreDatabase.defaultURL.lastPathComponent)
        let history = HistoryStore(url: database), savedQueries = SavedQueriesStore(url: database)
        let drafts = DraftStore(folder: surroundings.folder.appending(path: "drafts", directoryHint: .isDirectory))
        let schemas = SchemaCache(vault: vault, folder: surroundings.folder.appending(path: "schemas", directoryHint: .isDirectory))
        let settings = AppSettings(defaults: surroundings.defaults)
        let policies = AgentPolicyStore(vault: vault, authenticator: authenticator)
        let lock = surroundings.panels.lock(vault, authenticator)
        let repository = ConnectionRepository(vault: vault, standardDuration: { policies.policy.suggestedDuration }, authorizer: policies.accessAuthorizer)
        let windows = Windows(lock: lock)
        let editor = ConnectionEditor(windows: windows)
        // The same ones for the windows and for the agents. The sessions of a dump are in the registry too, so quitting waits for them.
        let dumps = DumpService(sessions: sessions), copies = PrivateCopies(folder: surroundings.folder.appending(path: "restores", directoryHint: .isDirectory))
        let workspaces = Workspaces(services: WorkspaceServices(
            provider: sessions, settings: settings, history: history, savedQueries: savedQueries, drafts: drafts, schemas: schemas, saveLocation: surroundings.panels.saveLocation,
            transfers: TransferServices(dumps: dumps, copies: copies, files: surroundings.panels.restoreFiles, close: OpenDatabases.close), editConnection: editor.edit, limitAgents: editor.limitAgents))

        let connections = ConnectionsModel(repository: repository, sessions: sessions) { connection in
            workspaces.open(connection)
            windows.show(.workspace(connection.id))
        } onDelete: { id in
            // The workspace first: without tabs the window has nothing to ask about, and its drafts are written before they are deleted.
            workspaces.close(id)
            windows.close(.workspace(id))
            drafts.delete(connectionID: id)
            await schemas.delete(connectionID: id)
            do { try await savedQueries.deleteAll(connectionID: id) } catch {
                await Notice(title: "The saved queries were not deleted", message: "The connection is gone, but its saved queries are still on this Mac. \(error.localizedDescription)").present()
            }
        }

        editor.connections = connections

        let directory = VaultDirectory(vault: vault)
        let audit = StoreAuditSink(history: history, connections: directory)
        let approvals = surroundings.panels.approvals(policies, authenticator)
        let approvedRequests = ApprovedRequests(authority: approvals, log: audit)
        let broker = AgentBroker(connections: directory, policies: policies, authority: approvedRequests, lock: lock, sessions: sessions,
                                 dumps: dumps, copies: copies, audit: approvedRequests)
        approvedRequests.connect(to: broker)
        approvals.connect(to: broker)
        policies.connect(to: broker)
        lock.connect(to: broker)

        self.settings = settings
        self.lock = lock
        self.policies = policies
        self.repository = repository
        self.history = history
        self.sessions = sessions
        self.approvedRequests = approvedRequests
        self.connections = connections
        self.workspaces = workspaces
        self.windows = windows
        self.broker = broker
        closeTunnels = surroundings.closeTunnels
        patience = surroundings.patience
        notice = surroundings.panels.notice
        question = surroundings.panels.question
        updater = surroundings.updates.map { Updater($0, settings: settings, lock: lock) { windows.show(.updates) } }
        agents = AgentService(broker: broker, socketPath: surroundings.folder.appending(path: "agent.sock").path(percentEncoded: false))
        agentSettings = AgentSettingsModel(store: policies, tool: CommandLineTool(executable: surroundings.commandLineTool))
        agentSettings.connect(to: broker)
        activity = AgentActivityModel(history: history, sink: audit, running: approvedRequests)
        pasteRouter = PasteRouter(connections: connections) { [windows, connections] in
            guard let key = NSApplication.shared.keyWindow, let window = windows.window(.connections) else { return nil }
            if key === window { return (key, false) }
            return key.sheetParent === window && connections.form != nil ? (key, true) : nil
        }
        windows.onClose = { [workspaces] in if case .workspace(let id) = $0 { workspaces.close(id) } }
    }

    /// Reads the vault, locks if the user wants that, and starts to attend agents. Nothing may be shown before it returns.
    func start() async {
        followChanges()
        // Before an agent can run something. This is the only process that writes there, so the others are gone.
        try? await history.closeUnfinishedEntries("\(AppIdentity.appName) ended while it was running.")
        // A request that arrives now waits for the vault, which may be waiting for an answer of the user to the Keychain.
        Task { await agents.start() }
        await lock.start()
        // After a refusal, reading the vault again would open another dialog of the Keychain on top of the lock window.
        if lock.problem == nil { await policies.load() }
        updater?.start()
    }

    /// Ends everything in order: no more requests, then the sessions, then their tunnels.
    func stop() async {
        // The sessions have a limit of their own. This one is for whatever does not respect it.
        let limit = patience + .seconds(1)
        async let requests: Void = agents.stop(within: limit)
        async let updates: Void = wait(atMost: limit) { [updater] in await updater?.stop() }
        let closed = workspaces.closeAll()
        await wait(atMost: limit) { [sessions] in
            await sessions.closeAll()
            // Without this, the history would only say that nobody knows how they ended.
            for workspace in closed { await workspace.finishTransfers() }
        }
        await requests
        await updates
        // They also carry the requests to stop what was running.
        closeTunnels()
    }

    // MARK: -

    private func followChanges() {
        Task { [settings] in
            for await appearance in Observations({ settings.appearance }) { NSApplication.shared.appearance = appearance.nsAppearance }
        }
        Task { [repository, workspaces] in
            for await connections in Observations({ repository.all }) { workspaces.update(with: connections) }
        }
        Task { [weak self, broker] in
            for await count in await broker.pendingRequests() {
                guard let self else { return }
                let isOver = waitingRequests > 0 && count == 0
                waitingRequests = count
                if isOver { onNobodyWaiting?() }
            }
        }
        // The connection has a name, which nobody can see while the app is locked. The settings and the menu have the ones of before (D1-2).
        Task { [weak self, lock, policies, launch = Date.now] in
            var known: AgentAlarm?
            for await alarm in Observations({ lock.isContentHidden ? nil : policies.alarm }) {
                guard let alarm, alarm != known, alarm.date >= launch else { continue }
                known = alarm
                guard let self else { return }
                if await notice(Notice(alarm)) { windows.show(.activity) }
            }
        }
        // The vault that could not be read before can be read now.
        Task { [repository, policies] in
            for await isLoaded in Observations({ repository.state == .loaded }) where isLoaded { await policies.load() }
        }
        Task { [lock, windows, policies] in
            for await isHidden in Observations({ lock.isContentHidden }) where !isHidden {
                windows.openWaiting()
                // The lock can also be the one that could not read the vault before.
                await policies.load()
            }
        }
    }
}

/// Edits a connection from its workspace. The workspaces exist before the model of the connections window.
@MainActor
private final class ConnectionEditor {
    weak var connections: ConnectionsModel?
    private let windows: Windows

    init(windows: Windows) { self.windows = windows }

    func edit(_ id: ConnectionConfig.ID) {
        windows.show(.connections)
        connections?.edit(id)
    }

    func limitAgents(of connection: ConnectionConfig) { Task { await connections?.limitAgents(of: connection) } }
}

// `DBAgent` and `DBWorkspaceUI` do not know each other. The names of the modules say that this is on purpose.
extension DBAgent.PrivateCopies: DBWorkspaceUI.RestoreCopying {}
extension DBAgent.PrivateCopy: DBWorkspaceUI.RestoreCopy {}

/// `DBAgent` does not know the vault, and the vault does not know agents.
private struct VaultDirectory: ConnectionDirectory {
    let vault: ConnectionVault
    func allConnections() async throws -> [ConnectionConfig] { try await vault.connections() }
}
