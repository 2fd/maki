import DBCore
import DBStore
import Foundation
import Testing
@testable import DBApprovalUI

/// The link to the CLI (CLI-6).
struct CommandLineToolTests {
    private let folder: TemporaryFolder
    private let tool: CommandLineTool
    private var bin: URL { folder.url.appending(path: "bin", directoryHint: .isDirectory) }
    private var link: URL { bin.appending(path: "makisql", directoryHint: .notDirectory) }

    init() throws {
        folder = try TemporaryFolder()
        tool = CommandLineTool(executable: folder.url.appending(path: "Applications/Maki.app/Contents/Helpers/makisql"), name: "makisql")
        try makeFile(at: tool.executable, "#!/bin/sh", isExecutable: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    private func makeLink(to target: String) throws { try FileManager.default.createSymbolicLink(atPath: link.path(), withDestinationPath: target) }

    @Test func installsAndRemoves() throws {
        #expect(tool.status(in: bin) == .missing)
        try tool.install(in: bin)
        #expect(tool.status(in: bin) == .installed)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path()) == tool.executable.path())
        try tool.install(in: bin)
        try tool.remove(from: bin)
        #expect(tool.status(in: bin) == .missing)
        try tool.remove(from: bin)
        #expect(FileManager.default.fileExists(atPath: tool.executable.path()))
    }

    @Test func createsTheFolder() throws {
        let new = folder.url.appending(path: "home/.local/bin")
        try tool.install(in: new)
        #expect(tool.status(in: new) == .installed)
    }

    @Test func neverTouchesTheFilesOfOthers() throws {
        func check(_ what: String) throws {
            #expect(tool.status(in: bin) == .occupied, "\(what)")
            #expect(throws: CommandLineToolError.occupied(link.path())) { try tool.install(in: bin) }
            #expect(throws: CommandLineToolError.occupied(link.path())) { try tool.remove(from: bin) }
        }
        try makeFile(at: link, "mine")
        try check("a file")
        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: false)
        try check("a folder")
        try FileManager.default.removeItem(at: link)
        for target in ["/usr/bin/true", "/Applications/Other.app/Contents/Helpers/makisql", "/Applications/Maki.app/Contents/Helpers/other", "../elsewhere/makisql", "/gone"] {
            try makeLink(to: target)
            try check("a link to \(target)")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path()) == target)
            try FileManager.default.removeItem(at: link)
        }
    }

    @Test func aLinkToAnotherCopyOfTheAppIsUpdated() throws {
        try makeLink(to: "/Users/ada/Downloads/Maki.app/Contents/Helpers/makisql")
        #expect(tool.status(in: bin) == .outdated)
        try tool.install(in: bin)
        #expect(tool.status(in: bin) == .installed)
    }

    @Test func saysWhyItCannotInstall() throws {
        try #require(chmod(bin.path(), 0o555) == 0)
        defer { chmod(bin.path(), 0o755) }
        #expect(throws: CommandLineToolError.notWritable(bin.path())) { try tool.install(in: bin) }
        let moved = CommandLineTool(executable: URL(filePath: "/private/var/folders/x/AppTranslocation/1/d/Maki.app/Contents/Helpers/makisql"), name: "makisql")
        #expect(throws: CommandLineToolError.appNotInstalled) { try moved.install(in: bin) }
        let missing = CommandLineTool(executable: folder.url.appending(path: "Nothing.app/Contents/Helpers/makisql"), name: "makisql")
        #expect(throws: CommandLineToolError.self) { try missing.install(in: folder.url) }
    }

    @MainActor
    @Test func settingsRememberTheChosenFolder() async throws {
        let suite = "approval-ui-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AgentPolicyStore(vault: ConnectionVault(backend: InMemoryVaultBackend()), authenticator: FakeDevice().authenticator())
        func model() -> AgentSettingsModel {
            AgentSettingsModel(store: store, tool: tool, home: folder.url.appending(path: "home"), otherFolders: [], defaults: defaults)
        }
        let first = model()
        #expect(first.installation == nil)
        #expect(first.shown(first.suggestedFolder) == "~/.local/bin")
        first.install(in: bin)
        #expect(first.installation?.folder.path() == bin.path())
        #expect(first.toolProblem == nil)
        let second = model()
        #expect(second.installation?.folder.path() == bin.path())
        #expect(second.installation?.isOutdated == false)
        second.uninstall()
        #expect(second.installation == nil)
        try makeFile(at: link, "mine")
        second.install(in: bin)
        #expect(second.installation == nil)
        #expect(second.toolProblem?.contains("already exists") == true)
    }
}
