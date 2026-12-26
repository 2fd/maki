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

    init() throws {
        home = try TemporaryFolder()
        let store = AgentPolicyStore(vault: ConnectionVault(backend: InMemoryVaultBackend()), authenticator: FakeDevice().authenticator())
        let defaults = try #require(UserDefaults(suiteName: "approval-ui-\(UUID().uuidString)"))
        model = AgentSettingsModel(store: store, tool: CommandLineTool(executable: URL(filePath: "/nothing/makisql")), home: home.url, otherFolders: [], defaults: defaults)
    }

    @Test func installsAndRemoves() throws {
        #expect(model.skillState == .notInstalled && model.skillProblem == nil)
        #expect(model.shown(model.skill.file.deletingLastPathComponent()) == "~/.agents/skills/\(AppIdentity.cliName)")
        model.installSkill()
        #expect(model.skillState == .installed && model.skillProblem == nil)
        #expect(FileManager.default.fileExists(atPath: skill.path()))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path())) != nil)
        model.removeSkill()
        #expect(model.skillState == .notInstalled && !FileManager.default.fileExists(atPath: skill.path()))
    }

    @Test func aSkillThatLostItsLinkIsUpdated() throws {
        model.installSkill()
        try FileManager.default.removeItem(at: link)
        model.lookAtFiles()
        #expect(model.skillState == .outdated)
        model.installSkill()
        #expect(model.skillState == .installed)
    }

    /// Somebody may edit it while the window shows that it is up to date.
    @Test func editsAreOnlyLostWhenTheUserSaysSo() throws {
        model.installSkill()
        let edited = try String(contentsOf: skill, encoding: .utf8) + "\nMine.\n"
        try Data(edited.utf8).write(to: skill)
        model.removeSkill()
        #expect(model.skillState == .edited)
        #expect(model.skillProblem?.contains("was edited after it was installed. Nothing was changed.") == true)
        model.installSkill()
        #expect(model.skillState == .edited && (try? String(contentsOf: skill, encoding: .utf8)) == edited)
        model.installSkill(replacingEdits: true)
        #expect(model.skillState == .installed && model.skillProblem == nil)
        try Data(edited.utf8).write(to: skill)
        model.removeSkill(discardingEdits: true)
        #expect(model.skillState == .notInstalled && model.skillProblem == nil)
    }

    @Test func theFilesOfOthersStay() async throws {
        try makeFile(at: skill, "someone else’s")
        model.lookAtFiles()
        guard case .blocked = model.skillState else { throw Timeout(description: "It is not blocked") }
        model.installSkill()
        #expect(model.skillProblem?.contains("did not install it. Nothing was changed.") == true)
        #expect(try String(contentsOf: skill, encoding: .utf8) == "someone else’s")
        // The user moves it away, and comes back to the window.
        try FileManager.default.removeItem(at: skill.deletingLastPathComponent())
        await model.load()
        #expect(model.skillState == .notInstalled && model.skillProblem == nil)
    }

    @Test func aFolderThatCannotBeWrittenIsExplained() throws {
        try #require(chmod(home.url.path(), 0o555) == 0)
        defer { chmod(home.url.path(), 0o755) }
        model.installSkill()
        #expect(model.skillState == .notInstalled)
        #expect(model.skillProblem?.contains("could not be used") == true)
    }
}
