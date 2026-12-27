import DBCore
import Darwin
import Foundation
import Testing
@testable import DBAgent

/// The skill for each agent of the user (CLI-8), always in a temporary home.
struct SkillPlacesTests {
    private let home = TemporaryFolder().create()
    private let name = AppIdentity.cliName
    private var places: SkillPlaces { SkillPlaces(home: home.url) }
    private let claude = SkillPlaces.Place.link(.claudeCode), cline = SkillPlaces.Place.link(SkillAgent.all.first { $0.name == "Cline" }!)
    private var file: String { home.path + ".agents/skills/\(name)/SKILL.md" }

    private func link(_ folder: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: home.path + folder + "/" + name) }
    private func create(_ folder: String) throws { try FileManager.default.createDirectory(atPath: home.path + folder, withIntermediateDirectories: true) }
    private func write(_ text: String) throws { try Data(text.utf8).write(to: URL(filePath: file)) }
    private func states() -> [SkillInstaller.State] { [.shared, claude, cline].map(places.state) }

    @Test func onlyTheAgentsOfThisMacAreShown() throws {
        #expect(places.all == [.shared, claude] && places.readers.isEmpty)
        for folder in [".codex", ".gemini", ".cline"] { try create(folder) }
        #expect(places.all == [.shared, claude, cline] && places.readers == ["Codex", "Gemini CLI"])
    }

    @Test func eachAgentHasItsOwnLinkToOneFile() throws {
        try places.install(at: cline)
        #expect(states() == [.installed, .notInstalled, .installed])
        #expect(link(".cline/skills") == "../../.agents/skills/\(name)" && link(".claude/skills") == nil)
        try places.install(at: claude)
        try places.remove(from: cline)
        #expect(states() == [.installed, .installed, .notInstalled] && FileManager.default.fileExists(atPath: file))
    }

    @Test func updatingOneUpdatesAll() throws {
        for place in [claude, cline] { try places.install(at: place) }
        try write(SealedSkill.seal("---\nname: \(name)\ndescription: Old.\n---\n\n# Old\n"))
        #expect(states() == [.outdated, .outdated, .outdated])
        try places.install(at: claude)
        #expect(states() == [.installed, .installed, .installed])
    }

    @Test func removingTheFileRemovesTheLinks() throws {
        for place in [claude, cline] { try places.install(at: place) }
        try places.remove(from: .shared)
        #expect(states() == [.notInstalled, .notInstalled, .notInstalled])
        #expect(link(".claude/skills") == nil && link(".cline/skills") == nil && !FileManager.default.fileExists(atPath: file))
    }

    /// A link loses nothing, and the file only when the user says so.
    @Test func anEditedFileCanBeLinkedButNotReplaced() throws {
        try places.install(at: claude)
        try write(SealedSkill.seal(AgentSkill.text) + "\nMine.\n")
        try places.install(at: cline)
        #expect(states() == [.edited, .edited, .edited])
        #expect(throws: SkillInstallerError.edited(path: file)) { try places.install(at: .shared) }
        #expect(throws: SkillInstallerError.edited(path: file)) { try places.remove(from: .shared) }
        #expect(link(".claude/skills") != nil && link(".cline/skills") != nil, "Nothing was changed")
        try places.remove(from: cline)
        #expect(link(".cline/skills") == nil)
        #expect(try String(contentsOfFile: file, encoding: .utf8).hasSuffix("Mine.\n"))
        try places.remove(from: .shared, discardingEdits: true)
        #expect(states() == [.notInstalled, .notInstalled, .notInstalled])
    }

    /// `~/.claude/skills` can be a link of the user to `~/.agents/skills`.
    @Test func foldersThatTheUserJoinedNeedNoLink() throws {
        try create(".agents/skills")
        try create(".claude")
        #expect(symlink("../.agents/skills", home.path + ".claude/skills") == 0)
        #expect(places.isJoined(claude) && !places.isJoined(cline) && !places.isJoined(.shared))
        try places.install(at: .shared)
        #expect(places.state(of: claude) == .installed)
        try places.remove(from: claude)
        #expect(places.state(of: .shared) == .installed)
    }

    @Test func whatIsOfSomebodyElseStays() throws {
        try places.install(at: .shared)
        try create(".claude/skills/\(name)")
        #expect(places.state(of: claude) == .blocked(path: home.path + ".claude/skills/\(name)"))
        #expect(throws: SkillInstallerError.self) { try places.install(at: claude) }
        #expect(throws: SkillInstallerError.self) { try places.remove(from: claude) }
        // It does not keep the file from going.
        try places.remove(from: .shared)
        #expect(places.state(of: .shared) == .notInstalled && FileManager.default.fileExists(atPath: home.path + ".claude/skills/\(name)"))
    }
}
