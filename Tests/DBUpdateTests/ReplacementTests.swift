import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBUpdate

/// The new app in the place of the old one, and what happens when it does not work (UPD-7).
@Suite(.timeLimit(.minutes(2)))
final class ReplacementTests {
    private struct Refused: Error {}
    private let folder: TemporaryFolder
    private let installed: URL
    private let update: PreparedUpdate

    init() throws {
        folder = try TemporaryFolder()
        installed = try folder.folder("Applications").appending(path: "Maki.app", directoryHint: .isDirectory)
        update = PreparedUpdate(app: try folder.folder("staging").appending(path: "Maki.app", directoryHint: .isDirectory), version: version("0.2.0"))
        try SampleApp.make("0.1.0", at: installed)
        try SampleApp.make("0.2.0", at: update.app)
    }

    private var replacement: Replacement { Replacement(installed: installed, update: update, rules: .sample()) }

    @Test func theNewOneTakesThePlace() throws {
        let link = folder.url.appending(path: AppIdentity.cliName), tool = "Contents/Helpers/\(AppIdentity.cliName)"
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: installed.appending(path: tool))
        var versionThatOpened: String?
        try replacement.perform {
            versionThatOpened = SampleApp.version(of: installed)
            // The old one is still there, in case that this fails.
            #expect(SampleApp.version(of: update.app) == "0.1.0")
        }
        #expect(versionThatOpened == "0.2.0" && SampleApp.version(of: installed) == "0.2.0")
        #expect(try folder.contents == ["Applications", "Applications/Maki.app", AppIdentity.cliName])
        // The link of the user is the same, and goes to the new tool (CLI-6).
        #expect(FileManager.default.isExecutableFile(atPath: link.path) && link.resolvingSymlinksInPath() == installed.appending(path: tool))
        try AppRules.sample().check(installed, is: version("0.2.0"))
    }

    @Test func ifItDoesNotOpenTheOldOneComesBack() throws {
        #expect(throws: UpdateError.notOpened) { try replacement.perform { throw UpdateError.notOpened } }
        #expect(SampleApp.version(of: installed) == "0.1.0" && !exists(update.app.deletingLastPathComponent()))
    }

    /// Changed while the app was asking whether to quit.
    @Test func whatChangedInTheMeantimeIsNotInstalled() throws {
        try Data("other".utf8).write(to: update.app.appending(path: "Contents/Resources/AppIcon.icns"))
        #expect(throws: UpdateError.modified) { try replacement.perform { Issue.record("It opened") } }
        #expect(SampleApp.version(of: installed) == "0.1.0" && !exists(update.app))
    }

    /// Changed between the check and the exchange.
    @Test func whatChangedAtTheLastMomentIsTakenOut() throws {
        var replacement = replacement
        replacement.swap = { [update] (one, other) throws(UpdateError) in
            if SampleApp.version(of: other) == "0.2.0" { try? Data("other".utf8).write(to: update.app.appending(path: "Contents/Resources/AppIcon.icns")) }
            try Replacement.exchange(one, other)
        }
        #expect(throws: UpdateError.modified) { try replacement.perform { Issue.record("It opened") } }
        #expect(SampleApp.version(of: installed) == "0.1.0" && !exists(update.app))
    }

    @Test func aFailedExchangeChangesNothing() throws {
        var replacement = replacement
        replacement.swap = { (_, _) throws(UpdateError) in throw .notReplaced("Disk full.") }
        #expect(throws: UpdateError.notReplaced("Disk full.")) { try replacement.perform { Issue.record("It opened") } }
        #expect(SampleApp.version(of: installed) == "0.1.0" && !exists(update.app))
    }

    /// The worst case: the old one is not deleted, and the message says where it is.
    @Test func anAppThatCannotComeBackIsKept() throws {
        let calls = Mutex(0)
        var replacement = replacement
        replacement.swap = { (one, other) throws(UpdateError) in
            guard calls.withLock({ $0 += 1; return $0 }) == 1 else { throw .notReplaced("Gone.") }
            try Replacement.exchange(one, other)
        }
        #expect(throws: UpdateError.notRestored(path: update.app.path(percentEncoded: false))) { try replacement.perform { throw UpdateError.notOpened } }
        #expect(SampleApp.version(of: update.app) == "0.1.0")
    }

    @Test func aFolderWithoutPermission() throws {
        let parent = installed.deletingLastPathComponent()
        chmod(parent.path, 0o500)
        defer { chmod(parent.path, 0o700) }
        #expect(Installation(app: installed, team: Team("ABCDE12345")).obstacle == .notWritable)
        #expect { try replacement.perform { Issue.record("It opened") } } throws: { if case .notReplaced? = $0 as? UpdateError { true } else { false } }
        #expect(SampleApp.version(of: installed) == "0.1.0")
    }

    // MARK: Whether it can

    @Test func anAppThatCanReplaceItself() { #expect(Installation(app: installed, team: Team("ABCDE12345")).obstacle == nil) }

    @Test func whatHasToBeInstalledByHand() throws {
        #expect(Installation(app: installed, team: nil).obstacle == .unsigned)
        chmod(installed.path, 0o500)
        #expect(Installation(app: installed, team: Team("ABCDE12345")).obstacle == .notWritable)
        chmod(installed.path, 0o700)
        let copy = try folder.folder("AppTranslocation/5C3F/d").appending(path: "Maki.app")
        try FileManager.default.copyItem(at: installed, to: copy)
        #expect(Installation(app: copy, team: Team("ABCDE12345")).obstacle == .translocated)
        // `swift run`, for example.
        #expect(Installation(app: folder.url, team: Team("ABCDE12345")).obstacle == .notWritable)
        #expect(Set(Installation.Obstacle.allCases.map(\.explanation)).count == Installation.Obstacle.allCases.count)
    }
}
