import DBAgent
import DBCore
import Foundation
import Observation

/// What the user approved for a while (APR-9). `AgentBroker` is the real one.
public protocol StandingApprovalKeeping: AnyObject, Sendable {
    func standingApprovals() -> [StandingApproval]
    func endStandingApproval(_ id: StandingApproval.ID)
}

extension AgentBroker: StandingApprovalKeeping {}

/// Settings > CLI mode (SET-3).
@MainActor @Observable
public final class AgentSettingsModel {
    enum PolicyPart: Sendable, Hashable { case pause, approval }

    private static let folderKey = "cliFolder"
    static let timeouts: [TimeInterval] = [30, 60, 120, 300, 600]
    static let rowLimits = [100, 1_000, 5_000, 10_000, 50_000, 100_000]

    let store: AgentPolicyStore
    let tool: CommandLineTool
    /// Suggested first, because it never needs an administrator.
    let suggestedFolder: URL
    private let home: String
    let socketPath: String
    /// The question of macOS is open.
    private(set) var isChangingPolicy = false
    /// What went wrong with the last change, and in which part of the screen.
    private(set) var policyProblem: (part: PolicyPart, text: String)?
    /// Where the CLI is installed, and whether the link still points to this copy of the app.
    private(set) var installation: (folder: URL, isOutdated: Bool)?
    private(set) var toolProblem: String?
    let skill: SkillInstaller
    private(set) var skillState: SkillInstaller.State
    private(set) var skillProblem: String?
    /// The newest first.
    private(set) var standing: [StandingApproval] = []
    @ObservationIgnored private weak var keeper: (any StandingApprovalKeeping)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let usualFolders: [URL]

    /// - Parameter tool: the CLI inside the app bundle.
    public convenience init(store: AgentPolicyStore, tool: CommandLineTool) {
        self.init(store: store, tool: tool, home: .homeDirectory, otherFolders: ["/usr/local/bin", "/opt/homebrew/bin"].map { URL(filePath: $0) }, defaults: .standard)
    }

    init(store: AgentPolicyStore, tool: CommandLineTool, home: URL, otherFolders: [URL], defaults: UserDefaults, socketPath: String = AppIdentity.agentSocketPath) {
        self.store = store
        self.tool = tool
        self.defaults = defaults
        self.socketPath = socketPath
        self.home = home.path(percentEncoded: false)
        suggestedFolder = home.appending(path: ".local/bin", directoryHint: .isDirectory)
        usualFolders = [suggestedFolder, home.appending(path: "bin", directoryHint: .isDirectory)] + otherFolders
        skill = SkillInstaller(home: home)
        skillState = skill.state
        findInstallation()
    }

    var policy: AgentPolicy { store.policy }

    public func connect(to keeper: some StandingApprovalKeeping) { self.keeper = keeper }

    /// They end by themselves, so the screen asks again from time to time.
    func lookAtStanding() { standing = keeper?.standingApprovals() ?? [] }

    func endStanding(_ id: StandingApproval.ID) {
        keeper?.endStandingApproval(id)
        lookAtStanding()
    }

    func load() async {
        await store.load()
        lookAtFiles()
    }

    /// Whether the tool and the skill are where they were.
    func lookAtFiles() {
        findInstallation()
        let state = skill.state
        // The user solved it in another app.
        if state != skillState { skillProblem = nil }
        skillState = state
    }

    /// Without Touch ID the password is the only way to approve, and also to turn it on again.
    func setAllowsPassword(_ isAllowed: Bool) async {
        if !isAllowed, let problem = store.biometryProblem {
            policyProblem = (.approval, "\(problem.explanation) Until it works, the password is the only way to approve, so it can’t be turned off.")
            return
        }
        await change(.approval) { $0.allowsPasswordFallback = isAllowed }
    }

    func change(_ part: PolicyPart, _ change: (inout AgentPolicy) -> Void) async {
        isChangingPolicy = true
        policyProblem = nil
        do { try await store.update(change) } catch { policyProblem = (part, error.localizedDescription) }
        isChangingPolicy = false
    }

    // MARK: Command line tool

    func install(in folder: URL) {
        toolProblem = nil
        do {
            try tool.install(in: folder)
            defaults.set(folder.path(percentEncoded: false), forKey: Self.folderKey)
        } catch { toolProblem = error.localizedDescription }
        findInstallation()
    }

    func uninstall() {
        guard let installation else { return }
        toolProblem = nil
        do { try tool.remove(from: installation.folder) } catch { toolProblem = error.localizedDescription }
        findInstallation()
    }

    // MARK: Skill

    func installSkill(replacingEdits: Bool = false) { changeSkill { () throws(SkillInstallerError) in try skill.install(replacingEdits: replacingEdits) } }
    func removeSkill(discardingEdits: Bool = false) { changeSkill { () throws(SkillInstallerError) in try skill.remove(discardingEdits: discardingEdits) } }

    private func changeSkill(_ change: () throws(SkillInstallerError) -> Void) {
        skillProblem = nil
        do { try change() } catch { skillProblem = error.localizedDescription }
        skillState = skill.state
    }

    // MARK: -

    /// `~/.local/bin`
    func shown(_ folder: URL) -> String {
        var path = folder.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let base = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(base) ? "~/" + path.dropFirst(base.count) : path
    }

    private func findInstallation() {
        let chosen = defaults.string(forKey: Self.folderKey).map { URL(filePath: $0, directoryHint: .isDirectory) }
        let folders = [chosen].compactMap(\.self) + usualFolders
        let found = folders.map { ($0, tool.status(in: $0)) }
        installation = found.first { $0.1 == .installed }.map { ($0.0, false) } ?? found.first { $0.1 == .outdated }.map { ($0.0, true) }
    }
}
