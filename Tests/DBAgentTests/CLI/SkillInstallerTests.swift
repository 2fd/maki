import DBCore
import Darwin
import Foundation
import Testing
@testable import DBAgent

/// CLI-8: `skill install` and the type behind it, always in a temporary home.
struct SkillInstallerTests {
    private let home = TemporaryFolder().create()
    private let name = AppIdentity.cliName
    private var installer: SkillInstaller { SkillInstaller(home: home.url) }
    private var skill: String { home.path + ".agents/skills/" + name }
    private var file: String { skill + "/SKILL.md" }
    private var link: String { home.path + ".claude/skills/" + name }

    private func text(_ path: String) -> String? { (try? Data(contentsOf: URL(filePath: path))).map { String(decoding: $0, as: UTF8.self) } }
    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(filePath: path))
    }
    private func target(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }
    private func number(_ path: String) -> ino_t? {
        var status = stat()
        return lstat(path, &status) == 0 ? status.st_ino : nil
    }

    /// What another version of this app left.
    private var otherVersion: String { SealedSkill.seal("---\nname: \(name)\ndescription: Old.\n---\n\n# Old\n") }

    // MARK: Install

    @Test func itIsInstalledWithALinkForClaudeCode() throws {
        #expect(installer.state == .notInstalled)
        #expect(try installer.install() == .installed)
        #expect(installer.state == .installed)
        #expect(SkillFolder.path(installer.file) == file && installer.link.map(SkillFolder.path) == link)
        #expect(target(link) == "../../.agents/skills/\(name)")
        #expect(text(link + "/SKILL.md") == text(file) && FileManager.default.isReadableFile(atPath: file))
        // Nothing temporary stays.
        #expect(try FileManager.default.contentsOfDirectory(atPath: skill) == ["SKILL.md"])
        #expect(home.names == [".agents", ".claude"])
    }

    /// The mark is in the front matter, where agents do not read it.
    @Test func theFileIsTheSkillWithAMark() throws {
        try installer.install()
        let lines = try #require(text(file)).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[3] == "metadata:" && lines[4] == "  installed-by: \(name)" && lines[5].wholeMatch(of: /\ \ sha256: "[0-9a-f]{64}"/) != nil && lines[6] == "---")
        #expect((lines[..<3] + lines[6...]).joined(separator: "\n") == AgentSkill.text)
    }

    @Test func installingAgainChangesNothing() throws {
        try installer.install()
        let before = number(file)
        #expect(try installer.install() == .unchanged)
        #expect(try installer.install(replacingEdits: true) == .unchanged)
        #expect(number(file) == before)
    }

    @Test func anotherVersionIsReplaced() throws {
        try installer.install()
        try write(otherVersion, to: file)
        #expect(installer.state == .outdated)
        #expect(try installer.install() == .updated)
        #expect(installer.state == .installed && text(file) == SealedSkill.seal(AgentSkill.text))
    }

    @Test func aMissingLinkComesBack() throws {
        try installer.install()
        #expect(unlink(link) == 0)
        #expect(installer.state == .outdated)
        #expect(try installer.install() == .updated)
        #expect(installer.state == .installed && target(link) != nil)
    }

    /// `makisql skill > SKILL.md`
    @Test func aCopyMadeByHandGetsTheMark() throws {
        try write(AgentSkill.text, to: file)
        #expect(installer.state == .outdated)
        #expect(try installer.install() == .updated)
        #expect(installer.state == .installed && text(file) == SealedSkill.seal(AgentSkill.text))
    }

    @Test func anEditedFileIsOnlyReplacedWhenAsked() throws {
        try installer.install()
        let edited = try #require(text(file)) + "\nAlways use the staging connection.\n"
        try write(edited, to: file)
        #expect(installer.state == .edited)
        #expect(throws: SkillInstallerError.edited(path: file)) { try installer.install() }
        #expect(text(file) == edited)
        #expect(try installer.install(replacingEdits: true) == .updated)
        #expect(installer.state == .installed)

        // The same with an older one.
        try write(otherVersion.replacing("Old", with: "Mine"), to: file)
        #expect(installer.state == .edited)
    }

    // MARK: What is not ours

    @Test(arguments: [
        "---\nname: makisql\ndescription: Mine.\n---\n\n# Mine\n", "", "\u{0}\u{FFFD}",
        // A mark that is not whole.
        "---\nname: makisql\nmetadata:\n  installed-by: makisql\n  sha256: \"abc\"\n---\n",
    ])
    func aFileOfSomebodyElseStays(_ contents: String) throws {
        try write(contents, to: file)
        #expect(installer.state == .blocked(path: file))
        for replacingEdits in [false, true] { #expect(throws: SkillInstallerError.blocked(path: file)) { try installer.install(replacingEdits: replacingEdits) } }
        #expect(throws: SkillInstallerError.blocked(path: file)) { try installer.remove(discardingEdits: true) }
        #expect(text(file) == contents && home.names == [".agents"])
    }

    @Test func filesThatAreNotTextOrAreTooLargeStay() throws {
        try write("", to: file)
        for contents in [Data([0xFF, 0xFE, 0x00]), Data(repeating: UInt8(ascii: "x"), count: 1024 * 1024 + 1)] {
            try contents.write(to: URL(filePath: file))
            #expect(installer.state == .blocked(path: file))
        }
        #expect(unlink(file) == 0 && mkfifo(file, 0o600) == 0)
        // Reading a pipe would wait for ever.
        #expect(installer.state == .blocked(path: file))
        #expect(unlink(file) == 0 && mkdir(file, 0o700) == 0)
        #expect(throws: SkillInstallerError.blocked(path: file)) { try installer.install(replacingEdits: true) }
    }

    @Test func linksInTheFolderAreNotFollowed() throws {
        let victim = home.path + "victim"
        try write(SealedSkill.seal(AgentSkill.text), to: victim + "/SKILL.md")
        try FileManager.default.createDirectory(atPath: home.path + ".agents/skills", withIntermediateDirectories: true)
        #expect(symlink(victim, skill) == 0)
        #expect(throws: SkillInstallerError.blocked(path: skill)) { try installer.install(replacingEdits: true) }
        #expect(throws: SkillInstallerError.blocked(path: skill)) { try installer.remove(discardingEdits: true) }

        #expect(unlink(skill) == 0 && mkdir(skill, 0o700) == 0 && symlink(victim + "/SKILL.md", file) == 0)
        #expect(throws: SkillInstallerError.blocked(path: file)) { try installer.install(replacingEdits: true) }
        // Neither to create something where a link points.
        #expect(unlink(file) == 0 && symlink(home.path + "new", file) == 0)
        #expect(throws: SkillInstallerError.blocked(path: file)) { try installer.install(replacingEdits: true) }
        #expect(home.names == [".agents", "victim"] && text(victim + "/SKILL.md") != nil)
    }

    @Test func somethingElseInThePlaceOfTheLinkStops() throws {
        try write("# Mine", to: link + "/SKILL.md")
        #expect(installer.state == .blocked(path: link))
        #expect(throws: SkillInstallerError.blocked(path: link)) { try installer.install(replacingEdits: true) }
        // Nothing is done by halves.
        #expect(home.names == [".claude"] && text(link + "/SKILL.md") == "# Mine")

        try FileManager.default.removeItem(atPath: link)
        #expect(symlink("../../other/\(name)", link) == 0)
        #expect(throws: SkillInstallerError.blocked(path: link)) { try installer.install(replacingEdits: true) }
        #expect(target(link) == "../../other/\(name)")
    }

    @Test func aFileInThePlaceOfTheFolderStops() throws {
        try write("", to: home.path + ".agents/skills")
        #expect(installer.state == .blocked(path: home.path + ".agents/skills"))
        #expect(throws: SkillInstallerError.blocked(path: home.path + ".agents/skills")) { try installer.install(replacingEdits: true) }
        #expect(home.names == [".agents"])
    }

    // MARK: Folders of the user

    /// The user keeps the folders in another place, and the link has to work from there.
    @Test func foldersBehindLinksOfTheUser() throws {
        #expect(mkdir(home.path + "dotfiles", 0o700) == 0 && mkdir(home.path + "dotfiles/claude", 0o700) == 0 && symlink("dotfiles/claude", home.path + ".claude") == 0)
        #expect(try installer.install() == .installed)
        #expect(target(link) == "../../../.agents/skills/\(name)")
        #expect(text(link + "/SKILL.md") != nil && installer.state == .installed)
        try installer.remove()
        #expect(installer.state == .notInstalled && target(link) == nil)
    }

    @Test func aLinkMadeInAnotherWayIsRight() throws {
        try installer.install()
        #expect(unlink(link) == 0 && symlink(skill, link) == 0)
        #expect(installer.state == .installed)
        #expect(try installer.install() == .unchanged)
    }

    @Test(arguments: [true, false])
    func bothFoldersAreTheSame(_ exists: Bool) throws {
        #expect(mkdir(home.path + ".claude", 0o700) == 0 && symlink("../.agents/skills", home.path + ".claude/skills") == 0)
        if exists { try FileManager.default.createDirectory(atPath: home.path + ".agents/skills", withIntermediateDirectories: true) }
        #expect(try installer.install() == .installed)
        #expect(installer.state == .installed && target(skill) == nil && text(link + "/SKILL.md") != nil)
        try installer.remove()
        #expect(installer.state == .notInstalled && number(skill) == nil)
    }

    @Test func aFolderWithoutPermission() throws {
        #expect(mkdir(home.path + ".agents", 0o500) == 0)
        defer { chmod(home.path + ".agents", 0o700) }
        let error = #expect(throws: SkillInstallerError.self) { try installer.install() }
        guard case .failed(_, let reason) = error else { return #expect(Bool(false), "\(String(describing: error))") }
        #expect(reason == "Permission denied" || reason == "Operation not permitted")
        #expect(installer.state == .notInstalled)
    }

    // MARK: Remove

    @Test func removing() throws {
        try installer.remove()
        try installer.install()
        try installer.remove()
        #expect(installer.state == .notInstalled && number(skill) == nil && number(link) == nil)

        try installer.install()
        try write("mine", to: skill + "/notes.md")
        try installer.remove()
        #expect(try FileManager.default.contentsOfDirectory(atPath: skill) == ["notes.md"])
        #expect(number(link) == nil && installer.state == .notInstalled)
        // What is there does not stop it from coming back.
        #expect(try installer.install() == .installed)
    }

    @Test func editsAreOnlyDeletedWhenAsked() throws {
        try installer.install()
        try write(try #require(text(file)) + "mine", to: file)
        #expect(throws: SkillInstallerError.edited(path: file)) { try installer.remove() }
        #expect(installer.state == .edited)
        try installer.remove(discardingEdits: true)
        #expect(installer.state == .notInstalled)
    }

    // MARK: Command

    private func run(_ arguments: String...) async throws -> ToolRun {
        let home = home.url
        return try await runTool(["skill"] + arguments) { $0.home = home }
    }

    @Test func theSkillIsPrintedWithoutTheApp() async throws {
        let run = try await run()
        #expect(run.code == 0 && run.output == AgentSkill.text && run.errors.isEmpty && home.names == [])
    }

    @Test func theCommandInstallsInTheHome() async throws {
        let first = try await run("install")
        #expect(first.code == 0 && first.output == file + "\n")
        #expect(first.errors == "Installed, with the link “\(link)” for Claude Code. New sessions of your agents find it.\n")
        #expect(try await run("install").errors == "It was already installed. Nothing was changed.\n")

        try write(otherVersion, to: file)
        #expect(try await run("install").errors == "Updated.\n")
        #expect(installer.state == .installed)
    }

    @Test func theCommandInstallsInAFolder() async throws {
        let project = home.path + "project/.claude/skills"
        let run = try await run("install", "--dir", project)
        #expect(run.code == 0 && run.output == "\(project)/\(name)/SKILL.md\n" && run.errors == "Installed. New sessions of your agents find it.\n")
        #expect(home.names == ["project"] && SkillInstaller(folder: URL(filePath: project)).state == .installed)
        #expect(SkillInstaller(folder: URL(filePath: project)).link == nil)
    }

    /// The shell leaves it as it is after `=`.
    @Test func aTildeIsTheHome() async throws {
        #expect(try await run("install", "--dir=~/skills").output == home.path + "skills/\(name)/SKILL.md\n")
        #expect(home.names == ["skills"])
    }

    @Test func theCommandSaysWhyItStops() async throws {
        try installer.install()
        try write(try #require(text(file)) + "mine", to: file)
        let edited = try await run("install")
        #expect(edited.code == 2 && edited.output.isEmpty)
        #expect(try edited.error().code == "invalid_file")
        #expect(try edited.error().message == "“\(file)” was edited after it was installed. Nothing was changed. Use --force to replace it.")
        #expect(try await run("install", "--force").code == 0 && installer.state == .installed)

        try write("# Mine", to: file)
        let blocked = try await run("install", "--force")
        #expect(blocked.code == 2 && text(file) == "# Mine")
        #expect(try blocked.error().message == "“\(file)” already exists, and \(AppIdentity.appName) did not install it. Nothing was changed. Move it away, or choose another folder with --dir.")

        // A folder cannot be created in a file.
        let failed = try await run("install", "--dir", file + "/skills")
        #expect(failed.code == 1 && failed.output.isEmpty)
        #expect(try failed.error().code == "file_error")
        #expect(try failed.error().message == "“\(file)/skills” could not be used: Not a directory.")
    }

    @Test(arguments: [
        (["--force"], "“--dir” and “--force” are for “makisql skill install”."), (["--dir", "a"], "“--dir” and “--force” are for “makisql skill install”."),
        (["remove"], "“makisql skill” prints the skill, and “makisql skill install” installs it."), (["install", "a"], "“makisql skill” prints the skill, and “makisql skill install” installs it."),
        (["install", "--dir"], "“--dir” needs a value."), (["install", "--format", "json"], "“makisql skill” does not know the option “--format”. Its options are --dir, --force."),
    ])
    func mistakes(_ arguments: [String], _ message: String) throws {
        let error = try #require(throws: UsageError.self) { try ArgumentParser.parse(["skill"] + arguments) }
        #expect(error.message.hasPrefix(message.replacing("makisql", with: name)), "\(error.message)")
        #expect(error.command == .skill)
    }

    @Test func options() throws {
        #expect(try ArgumentParser.parse(["skill"]).action == .skill)
        #expect(try ArgumentParser.parse(["skill", "install"]).action == .installSkill(SkillOptions()))
        #expect(try ArgumentParser.parse(["skill", "--force", "install", "--dir=a"]).action == .installSkill(SkillOptions(folder: "a", replacesEdits: true)))
    }
}
