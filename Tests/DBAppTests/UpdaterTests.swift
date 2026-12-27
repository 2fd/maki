import AppKit
import DBCore
import DBDesign
import DBStore
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import DBApp
@testable import DBUpdate

/// GitHub, the disk and the process that replaces the app, for the tests of what the user sees.
@MainActor
final class UpdateWorld {
    nonisolated let list = Mutex<Result<[String], UpdateError>>(.success([]))
    nonisolated let checks = Mutex(0)
    nonisolated let problem = Mutex<UpdateError?>(nil)
    nonisolated let isHeld = Mutex(false)
    nonisolated let step = Mutex(UpdatePreparer.Step.downloading(0.5))
    let folder: TemporaryFolder
    let team: Team?
    var helperError: UpdateError?
    private(set) var helped: [PreparedUpdate] = []
    private(set) var pages: [String] = []
    var quits = 0
    var onQuit: () -> Void = {}

    init(_ versions: [String] = [], team: String = "ABCDE12345") throws {
        folder = try TemporaryFolder()
        self.team = Team(team)
        list.withLock { $0 = .success(versions) }
        try FileManager.default.createDirectory(at: folder.url.appending(path: "Maki.app"), withIntermediateDirectories: true)
    }

    var staged: URL { folder.url.appending(path: "staging/Maki.app", directoryHint: .isDirectory) }
    var isStaged: Bool { FileManager.default.fileExists(atPath: staged.path) }

    private struct Source: ReleaseSource {
        let world: UpdateWorld
        func list() async throws -> Data {
            world.checks.withLock { $0 += 1 }
            let versions = try world.list.withLock { $0 }.get()
            return try JSONSerialization.data(withJSONObject: versions.map {
                ["tag_name": "v\($0)", "draft": false, "prerelease": false, "assets": [["name": "maki-\($0)-arm64.dmg", "size": 10]]] as [String: Any]
            })
        }
        func download(_ release: Release, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {}
    }

    var surroundings: Updater.Surroundings {
        let app = folder.url.appending(path: "Maki.app"), staged = staged, team = team
        return Updater.Surroundings(
            current: ReleaseVersion("0.1.0")!, source: Source(world: self), installation: { Installation(app: app, team: team) },
            prepare: { [self] release, _, onStep in
                onStep(step.withLock { $0 })
                while isHeld.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
                if let problem = problem.withLock({ $0 }) { throw problem }
                try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
                return PreparedUpdate(app: staged, version: release.version)
            },
            cleanUp: {},
            startHelper: { [self] update in
                if let helperError { throw helperError }
                helped.append(update)
            },
            quit: { [self] in
                quits += 1
                onQuit()
            },
            openPage: { [self] in pages.append($0.absoluteString) }, report: UpdateReport(folder: folder.url), interval: .seconds(3600), retry: .milliseconds(20))
    }
}

/// When it looks for updates, what it says, and how it asks to quit (UPD-1, UPD-3, UPD-4).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct UpdaterTests {
    private func launch(_ world: UpdateWorld, connections: [ConnectionConfig] = [], server: RemoteServer = RemoteServer(), isLocked: Bool = false, checks: Bool = true,
                        question: @escaping @MainActor (Notice) -> Bool = { _ in true }) async throws -> (AppFixture, Updater) {
        let app = try await AppFixture(connections, server: server, isLocked: isLocked, updates: world.surroundings, question: question)
        app.services.settings.checksForUpdates = checks
        await app.services.start()
        return (app, try #require(app.services.updater))
    }

    // MARK: Check

    @Test func announcesAnUpdateWithoutOpeningAnything() async throws {
        let world = try UpdateWorld(["0.2.0", "0.10.0"]), (app, updater) = try await launch(world)
        try await eventually("it finds it") { updater.release != nil }
        #expect(updater.announced == ReleaseVersion("0.10.0") && updater.phase == .available && updater.obstacle == nil)
        #expect(app.services.windows.waiting.isEmpty && app.panels.notices.isEmpty && world.quits == 0 && world.pages.isEmpty)
        updater.openPage()
        #expect(world.pages == ["https://github.com/2fd/maki/releases/tag/v0.10.0"])
        updater.dismissBanner()
        #expect(updater.announced == nil && updater.release != nil)
        await app.services.stop()
    }

    @Test func aFailedAutomaticCheckIsSilentAndTriesAgain() async throws {
        let world = try UpdateWorld()
        world.list.withLock { $0 = .failure(.offline) }
        let (app, updater) = try await launch(world)
        try await eventually("it tries again") { world.checks.withLock { $0 } > 2 }
        #expect(updater.phase == .idle && updater.announced == nil && app.services.windows.waiting.isEmpty && app.panels.notices.isEmpty)
        world.list.withLock { $0 = .success(["0.2.0"]) }
        try await eventually("it finds it") { updater.announced != nil }
        await app.services.stop()
    }

    @Test func aManualCheckSaysWhatHappened() async throws {
        let world = try UpdateWorld(), (app, updater) = try await launch(world, checks: false)
        world.list.withLock { $0 = .failure(.tooManyRequests) }
        updater.checkNow()
        #expect(app.services.windows.waiting == [.updates])
        try await eventually("it fails") { updater.phase == .failed(UpdateError.tooManyRequests.localizedDescription, .check) }
        world.list.withLock { $0 = .success(["0.1.0"]) }
        updater.tryAgain()
        try await eventually("it is up to date") { updater.phase == .upToDate }
        world.list.withLock { $0 = .success(["0.2.0"]) }
        updater.checkNow()
        try await eventually("there is one") { updater.phase == .available }
        await app.services.stop()
    }

    @Test func theSettingTurnsTheAutomaticCheckOff() async throws {
        let world = try UpdateWorld(["0.2.0"]), (app, updater) = try await launch(world, checks: false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(world.checks.withLock { $0 } == 0 && updater.release == nil)
        app.services.settings.checksForUpdates = true
        try await eventually("it looks at once") { updater.release != nil }
        await app.services.stop()
    }

    @Test func aCopyThatCannotReplaceItselfOnlyLinks() async throws {
        let world = try UpdateWorld(["0.2.0"], team: "none"), (app, updater) = try await launch(world)
        try await eventually("it finds it") { updater.release != nil }
        #expect(updater.obstacle == .unsigned && updater.announced != nil)
        updater.install()
        #expect(updater.phase == .available && !world.isStaged && world.quits == 0)
        await app.services.stop()
    }

    // MARK: Install

    @Test func quitsAndLeavesTheRestToTheHelper() async throws {
        let world = try UpdateWorld(["0.2.0"]), (app, updater) = try await launch(world)
        try await eventually("it finds it") { updater.release != nil }
        #expect(updater.phase == .available && world.quits == 0)
        updater.install()
        try await eventually("it asks to quit") { world.quits == 1 }
        #expect(updater.phase == .quitting && world.helped.isEmpty)
        #expect(updater.willQuit() && world.helped.map(\.version) == [ReleaseVersion("0.2.0")])
        await app.services.stop()
        // The helper needs it.
        #expect(world.isStaged)
    }

    @Test func aFailedInstallSaysWhy() async throws {
        let world = try UpdateWorld(["0.2.0"]), (app, updater) = try await launch(world)
        try await eventually("it finds it") { updater.release != nil }
        world.problem.withLock { $0 = .notTrusted }
        updater.install()
        try await eventually("it fails") { updater.phase == .failed(UpdateError.notTrusted.localizedDescription, .install) }
        #expect(world.quits == 0 && updater.willQuit() && world.helped.isEmpty)
        world.problem.withLock { $0 = nil }
        updater.tryAgain()
        try await eventually("it asks to quit") { world.quits == 1 }
        updater.cancel()
        #expect(updater.phase == .available && !world.isStaged)
        await app.services.stop()
    }

    @Test func cancellingADownloadGoesBack() async throws {
        let world = try UpdateWorld(["0.2.0"]), (app, updater) = try await launch(world)
        try await eventually("it finds it") { updater.release != nil }
        world.isHeld.withLock { $0 = true }
        updater.install()
        try await eventually("it downloads") { updater.phase == .preparing(.downloading(0.5)) }
        updater.cancel()
        try await eventually("it goes back") { updater.phase == .available }
        #expect(world.quits == 0)
        // ⌘Q in the middle of a download is only that.
        updater.install()
        #expect(updater.willQuit() && world.helped.isEmpty)
        await app.services.stop()
        #expect(!world.isStaged && world.quits == 0)
    }

    /// The question about what is running is the same one as with ⌘Q, and “Cancel” also cancels the update.
    @Test func aCancelledQuitReplacesNothing() async throws {
        let world = try UpdateWorld(["0.2.0"]), shop = makeConnection(), asked = Journal()
        let (app, updater) = try await launch(world, connections: [shop]) { notice in
            asked.add(notice.message)
            return false
        }
        let delegate = AppDelegate(services: app.services) { true }
        try await app.runSlowQuery(on: shop)
        try await eventually("it finds it") { updater.release != nil }
        var reply: NSApplication.TerminateReply?
        world.onQuit = { reply = delegate.applicationShouldTerminate(.shared) }
        updater.install()
        try await eventually("the user answers") { reply != nil }
        #expect(reply == .terminateCancel && asked.entries == ["A query is still running and will be stopped."])
        #expect(world.helped.isEmpty && !world.isStaged)
        #expect(updater.phase == .available && !app.server.journal.contains("stopped SELECT pg_sleep(60)"))
        await app.services.stop()
    }

    @Test func aHelperThatDoesNotStartKeepsTheAppOpen() async throws {
        let world = try UpdateWorld(["0.2.0"]), (app, updater) = try await launch(world)
        try await eventually("it finds it") { updater.release != nil }
        world.helperError = .file("No such file.")
        updater.install()
        try await eventually("it asks to quit") { world.quits == 1 }
        #expect(!updater.willQuit() && updater.phase == .failed("No such file.", .install) && !world.isStaged)
        #expect(updater.willQuit())
        await app.services.stop()
    }

    // MARK: Lock

    @Test func whileLockedItNeitherShowsNorQuits() async throws {
        let world = try UpdateWorld(["0.2.0"]), (app, updater) = try await launch(world, isLocked: true)
        try await eventually("it finds it") { updater.release != nil }
        var opened: [WindowID] = []
        app.services.windows.connect { opened.append($0) }
        updater.checkNow()
        updater.install()
        try await Task.sleep(for: .milliseconds(200))
        #expect(opened.isEmpty && world.quits == 0)
        #expect(await app.services.lock.unlock())
        try await eventually("it goes on") { world.quits == 1 }
        #expect(opened == [.updates])
        updater.quitWasCancelled()
        await app.services.stop()
    }

    // MARK: Menu and channel

    private func item(_ services: AppServices) -> NSMenuItem? {
        let menu = NSHostingMenu(rootView: UpdateItem(services: services))
        menu.update()
        return menu.items.first { !$0.isSeparatorItem }
    }

    @Test func theItemOfTheMenu() async throws {
        let world = try UpdateWorld(), (app, updater) = try await launch(world, isLocked: true, checks: false), services = app.services
        #expect(item(services)?.title == "Check for Updates…" && item(services)?.isEnabled == false)
        #expect(await services.lock.unlock())
        #expect(item(services)?.isEnabled == true)
        world.list.withLock { $0 = .success(["0.2.0"]) }
        updater.checkNow()
        try await eventually("it finds it") { updater.release != nil }
        #expect(item(services)?.title == "Update to \(AppIdentity.appName) 0.2.0…")
        services.lock.lockNow()
        #expect(item(services)?.title == "Check for Updates…" && item(services)?.isEnabled == false)
        await services.stop()
    }

    @Test func nightlyHasNoUpdates() async throws {
        #expect(Updater.Surroundings.live(.nightly) == nil && Updater.Surroundings.live(.prod)?.current == ReleaseVersion(AppIdentity.version))
        let app = try await AppFixture()
        await app.services.start()
        #expect(app.services.updater == nil && item(app.services) == nil)
        await app.services.stop()
    }

    // MARK: Settings

    /// The same item as in the menu, with what is known next to it. It is where the user turns off the automatic check, so it works without it.
    @Test func theRowOfTheSettings() async throws {
        let world = try UpdateWorld(), (app, updater) = try await launch(world, checks: false), services = app.services
        var opened: [WindowID] = []
        services.windows.connect { opened.append($0) }
        func draw(_ name: String) async throws { try await self.draw("settings-updates-\(name)", Form { Section("Updates") { UpdateRow(services: services) } }.formStyle(.grouped).frame(width: 520, height: 130)) }
        try await draw("idle")
        #expect(world.checks.withLock { $0 } == 0)
        updater.checkNow()
        try await eventually("it looks") { updater.phase == .upToDate }
        #expect(opened == [.updates] && world.checks.withLock { $0 } == 1)
        try await draw("up-to-date")
        world.list.withLock { $0 = .success(["0.2.0"]) }
        updater.checkNow()
        try await eventually("it finds it") { updater.release != nil }
        try await draw("available")
        await services.stop()
    }

    // MARK: Pictures

    @Test func pictures() async throws {
        let app = try await AppFixture()
        await app.services.start()
        func draw(_ name: String, with versions: [String] = ["0.2.0"], team: String = "ABCDE12345", _ reach: (Updater, UpdateWorld) -> Void = { _, _ in }, until phase: Updater.Phase) async throws {
            let world = try UpdateWorld(versions, team: team), updater = Updater(world.surroundings, settings: app.services.settings, lock: app.services.lock) {}
            updater.checkNow()
            if phase != .checking { try await eventually("it looks") { updater.phase != .checking } }
            reach(updater, world)
            try await eventually("it is \(phase)") { updater.phase == phase }
            try await self.draw("update-\(name)", UpdateView(updater: updater))
            if name == "available" { try await self.draw("update-banner", UpdateBanner(updater: updater).frame(width: 860)) }
            world.isHeld.withLock { $0 = false }
            updater.cancel()
            await updater.stop()
        }
        func hold(_ step: UpdatePreparer.Step) -> (Updater, UpdateWorld) -> Void {
            { updater, world in
                world.isHeld.withLock { $0 = true }
                world.step.withLock { $0 = step }
                updater.install()
            }
        }
        try await draw("up-to-date", with: [], until: .upToDate)
        try await draw("available", until: .available)
        try await draw("by-hand", team: "none", until: .available)
        try await draw("downloading", hold(.downloading(0.4)), until: .preparing(.downloading(0.4)))
        try await draw("verifying", hold(.checking), until: .preparing(.checking))
        try await draw("quitting", { updater, _ in updater.install() }, until: .quitting)
        try await draw("failed", { updater, world in
            world.problem.withLock { $0 = .notTrusted }
            updater.install()
        }, until: .failed(UpdateError.notTrusted.localizedDescription, .install))
        try await draw("offline", with: [], { updater, world in
            world.list.withLock { $0 = .failure(.offline) }
            updater.checkNow()
        }, until: .failed(UpdateError.offline.localizedDescription, .check))
        await app.services.stop()
    }

    private func draw(_ name: String, _ view: some View) async throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = URL(filePath: environment["DEV_OUT"] ?? environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory).appending(path: "snapshots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size = NSHostingView(rootView: view).fittingSize
        for dark in [false, true] {
            let png = await SnapshotRenderer.png(of: view, size: size, dark: dark, after: .milliseconds(100))
            #expect(png.count > 2_000, "\(name) looks blank")
            try png.write(to: folder.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
        }
    }
}
