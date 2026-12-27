import DBCore
import DBStore
import Foundation
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// The skill in Settings > CLI mode (CLI-8), always in a home of its own.
@MainActor
struct SkillSettingsTests {
    private let home: TemporaryFolder
    private let model: AgentSettingsModel
    private var skill: URL { home.url.appending(path: ".agents/skills/\(AppIdentity.cliName)/SKILL.md") }
    private var link: URL { home.url.appending(path: ".claude/skills/\(AppIdentity.cliName)") }
    private var claude: SkillPlaces.Place { model.places.all[1] }
    private var state: SkillInstaller.State? { state(.shared) }
    private func state(_ place: SkillPlaces.Place) -> SkillInstaller.State? { model.skills.first { $0.id == place }?.state }

    init() throws {
        home = try TemporaryFolder()
        let store = AgentPolicyStore(vault: ConnectionVault(backend: InMemoryVaultBackend()), authenticator: FakeDevice().authenticator())
        let defaults = try #require(UserDefaults(suiteName: "approval-ui-\(UUID().uuidString)"))
        model = AgentSettingsModel(store: store, tool: CommandLineTool(executable: URL(filePath: "/nothing/makisql")), home: home.url, otherFolders: [], defaults: defaults)
    }

    @Test func installsAndRemoves() throws {
        #expect(state == .notInstalled && model.skillProblem == nil)
        #expect(model.skills.map(\.agents) == ["Codex, Cursor, Gemini CLI and others", "Claude Code"])
        #expect(model.skills.map(\.folder) == ["~/.agents/skills/\(AppIdentity.cliName)", "~/.claude/skills/\(AppIdentity.cliName)"])
        model.installSkill(at: .shared)
        #expect(state == .installed && model.skillProblem == nil)
        #expect(FileManager.default.fileExists(atPath: skill.path()))
        #expect(state(claude) == .notInstalled)
        model.installSkill(at: claude)
        #expect(state(claude) == .installed && (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path())) != nil)
        model.removeSkill(from: .shared)
        #expect(state == .notInstalled && !FileManager.default.fileExists(atPath: skill.path()))
    }

    /// Only the ones that the user has, by the folder of each one.
    @Test func theAgentsOfThisMacAreNamed() throws {
        for name in [".codex", ".config/opencode", ".cline"] { try FileManager.default.createDirectory(at: home.url.appending(path: name), withIntermediateDirectories: true) }
        model.lookAtFiles()
        #expect(model.skills.map(\.agents) == ["Codex and OpenCode", "Claude Code", "Cline"] && model.skills[2].folder == "~/.cline/skills/\(AppIdentity.cliName)")
    }

    @Test func aProblemIsShownWhereItHappened() throws {
        try makeFile(at: link, "someone else’s")
        model.installSkill(at: claude)
        #expect(model.skillProblem?.place == claude)
        model.installSkill(at: .shared)
        #expect(model.skillProblem == nil && state == .installed)
    }

    /// Somebody may edit it while the window shows that it is up to date.
    @Test func editsAreOnlyLostWhenTheUserSaysSo() throws {
        model.installSkill(at: .shared)
        let edited = try String(contentsOf: skill, encoding: .utf8) + "\nMine.\n"
        try Data(edited.utf8).write(to: skill)
        model.removeSkill(from: .shared)
        #expect(state == .edited)
        #expect(model.skillProblem?.text.contains("was edited after it was installed. Nothing was changed.") == true)
        model.installSkill(at: .shared)
        #expect(state == .edited && (try? String(contentsOf: skill, encoding: .utf8)) == edited)
        model.installSkill(at: .shared, replacingEdits: true)
        #expect(state == .installed && model.skillProblem == nil)
        try Data(edited.utf8).write(to: skill)
        model.removeSkill(from: .shared, discardingEdits: true)
        #expect(state == .notInstalled && model.skillProblem == nil)
    }

    @Test func theFilesOfOthersStay() async throws {
        try makeFile(at: skill, "someone else’s")
        model.lookAtFiles()
        guard case .blocked = state else { throw Timeout(description: "It is not blocked") }
        model.installSkill(at: .shared)
        #expect(model.skillProblem?.text.contains("did not install it. Nothing was changed.") == true)
        #expect(try String(contentsOf: skill, encoding: .utf8) == "someone else’s")
        // The user moves it away, and comes back to the window.
        try FileManager.default.removeItem(at: skill.deletingLastPathComponent())
        await model.load()
        #expect(state == .notInstalled && model.skillProblem == nil)
    }

    @Test func aFolderThatCannotBeWrittenIsExplained() throws {
        try #require(chmod(home.url.path(), 0o555) == 0)
        defer { chmod(home.url.path(), 0o755) }
        model.installSkill(at: .shared)
        #expect(state == .notInstalled)
        #expect(model.skillProblem?.text.contains("could not be used") == true)
    }
}
