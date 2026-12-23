import Foundation
import Testing
@testable import DBApp

/// One process for each channel (BLD-5).
@Suite(.timeLimit(.minutes(1)))
struct InstanceLockTests {
    @Test func onlyTheFirstOneGetsIt() throws {
        let folder = try TemporaryFolder(), support = folder.url.appending(path: "support", directoryHint: .isDirectory)
        #expect(InstanceLock.claim(in: support) == .claimed)
        // The lock belongs to the open file, so another one in the same process is like another process.
        #expect(InstanceLock.claim(in: support) == .taken)
        #expect(InstanceLock.claim(in: support) == .taken)
        let attributes = try FileManager.default.attributesOfItem(atPath: support.path(percentEncoded: false))
        #expect(attributes[.posixPermissions] as? Int == 0o700)
    }

    @Test func foldersDoNotShareIt() throws {
        let first = try TemporaryFolder(), second = try TemporaryFolder()
        #expect(InstanceLock.claim(in: first.url) == .claimed && InstanceLock.claim(in: second.url) == .claimed)
    }

    @Test func aFolderThatCannotBeUsedIsAProblem() throws {
        let folder = try TemporaryFolder(), file = folder.url.appending(path: "file")
        try Data("x".utf8).write(to: file)
        guard case .failed = InstanceLock.claim(in: file) else { Issue.record("A file is not a folder"); return }
        // A link could make the app write somewhere else.
        try FileManager.default.createSymbolicLink(at: folder.url.appending(path: "instance.lock"), withDestinationURL: file)
        guard case .failed = InstanceLock.claim(in: folder.url) else { Issue.record("It followed a link"); return }
    }
}
