import CryptoKit
import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBUpdate

/// From the list to an app that is ready, without touching the one that is installed (UPD-4, UPD-5).
@Suite(.timeLimit(.minutes(2)))
final class PreparationTests {
    private let folder: TemporaryFolder
    private let image = Data("disk image".utf8)
    private var installed: URL { folder.url.appending(path: "Applications/Maki.app", directoryHint: .isDirectory) }
    private var release: Release { Release(version: version("0.2.0"), size: image.count) }

    init() throws {
        folder = try TemporaryFolder()
        try SampleApp.make("0.1.0", at: folder.folder("Applications").appending(path: "Maki.app"))
    }

    private func volume(_ version: String = "0.2.0", identifier: String = AppIdentity.bundleIdentifier) throws -> URL {
        let volume = try folder.folder("volume of \(version)")
        try SampleApp.make(version, at: volume.appending(path: "Maki.app"), identifier: identifier)
        return volume
    }

    /// - Parameter imageSignature: these images have none, so without it any file passes.
    private func preparer(_ images: SampleImages, source: SampleSource? = nil, imageSignature: SignatureCheck? = nil) throws -> UpdatePreparer {
        var preparer = UpdatePreparer(source: source ?? SampleSource(image: image), images: images, rules: .sample(), checkImage: { try imageSignature?.check($0) }, installed: installed,
                                      folder: folder.url.appending(path: "updates", directoryHint: .isDirectory))
        let staging = folder.url.appending(path: "staging", directoryHint: .isDirectory)
        preparer.makeStaging = { _ in
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            return staging
        }
        return preparer
    }

    /// Nothing is left, and the installed app is the same.
    private func expectNothingChanged(_ images: SampleImages, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(!exists(folder.url.appending(path: "updates")) && !exists(folder.url.appending(path: "staging")), "\((try? folder.contents) ?? [])", sourceLocation: sourceLocation)
        #expect(images.attached.withLock { $0 } == images.ejected.withLock { $0 }, sourceLocation: sourceLocation)
        #expect(SampleApp.version(of: installed) == "0.1.0", sourceLocation: sourceLocation)
    }

    @Test func leavesTheNewAppReady() async throws {
        let images = SampleImages(try volume()), steps = Mutex<[UpdatePreparer.Step]>([])
        let update = try await preparer(images).prepare(release) { step in steps.withLock { $0.append(step) } }
        #expect(SampleApp.version(of: update.app) == "0.2.0" && update.version == version("0.2.0"))
        #expect(steps.withLock { $0 } == [.downloading(0), .downloading(1), .checking])
        #expect(try FileManager.default.attributesOfItem(atPath: update.app.deletingLastPathComponent().path)[.posixPermissions] as? Int == 0o700)
        update.discard()
        try expectNothingChanged(images)
    }

    @Test(arguments: [nil, "sha256:", "sha256:" + String(repeating: "0", count: 64), "md5:0cc175b9c0f1b6a831c399e269772661", ""] as [String?])
    func checksTheDigest(digest: String?) async throws {
        let images = SampleImages(try volume()), preparer = try preparer(images)
        guard let digest else {
            let real = "sha256:" + SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
            try await preparer.prepare(Release(version: version("0.2.0"), size: image.count, digest: real)) { _ in }.discard()
            return
        }
        await #expect(throws: UpdateError.damagedDownload) { try await preparer.prepare(Release(version: version("0.2.0"), size: self.image.count, digest: digest)) { _ in } }
        #expect(images.attached.withLock { $0 } == 0)
        try expectNothingChanged(images)
    }

    @Test func checksTheSize() async throws {
        let images = SampleImages(try volume()), preparer = try preparer(images)
        await #expect(throws: UpdateError.damagedDownload) { try await preparer.prepare(Release(version: version("0.2.0"), size: 99)) { _ in } }
        try expectNothingChanged(images)
    }

    /// The system does not get to read a disk image that nobody signed.
    @Test func doesNotOpenAnUnsignedImage() async throws {
        let images = SampleImages(try volume()), preparer = try preparer(images, imageSignature: .diskImage(team: #require(Team("ABCDE12345"))))
        await #expect(throws: UpdateError.notTrusted) { try await preparer.prepare(self.release) { _ in } }
        #expect(images.attached.withLock { $0 } == 0)
        try expectNothingChanged(images)
    }

    @Test func anImageThatDoesNotOpen() async throws {
        let images = SampleImages(nil), preparer = try preparer(images)
        await #expect(throws: UpdateError.unreadableImage) { try await preparer.prepare(self.release) { _ in } }
        try expectNothingChanged(images)
    }

    @Test func anImageWithSomethingElse() async throws {
        let empty = SampleImages(try folder.folder("empty")), first = try preparer(empty)
        await #expect(throws: UpdateError.noAppInImage) { try await first.prepare(self.release) { _ in } }
        try expectNothingChanged(empty)
        let other = SampleImages(try volume(identifier: "com.example.other")), second = try preparer(other)
        await #expect(throws: UpdateError.notTrusted) { try await second.prepare(self.release) { _ in } }
        try expectNothingChanged(other)
        // A link to an app of the user.
        let trap = try folder.folder("trap")
        try FileManager.default.createSymbolicLink(at: trap.appending(path: "Maki.app"), withDestinationURL: installed)
        let linked = SampleImages(trap), third = try preparer(linked)
        await #expect(throws: UpdateError.noAppInImage) { try await third.prepare(self.release) { _ in } }
        try expectNothingChanged(linked)
    }

    @Test func anImageWithAnotherVersion() async throws {
        let images = SampleImages(try volume("0.1.5")), preparer = try preparer(images)
        await #expect(throws: UpdateError.wrongVersion) { try await preparer.prepare(self.release) { _ in } }
        try expectNothingChanged(images)
    }

    @Test func cancellingLeavesNothing() async throws {
        let images = SampleImages(try volume())
        let slow = try preparer(images, source: SampleSource(image: image) { try await Task.sleep(for: .seconds(50)) }), release = release
        let started = Mutex(false)
        let task = Task { try await slow.prepare(release) { _ in started.withLock { $0 = true } } }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try expectNothingChanged(images)
        // While the disk image is open: it still has to be ejected.
        let running = Mutex<Task<PreparedUpdate, any Error>?>(nil)
        let mounted = SampleImages(folder.url.appending(path: "volume of 0.2.0")) { running.withLock { $0?.cancel() } }, second = try preparer(mounted, source: SampleSource(image: image) { try await Task.sleep(for: .milliseconds(100)) })
        let other = Task { try await second.prepare(release) { _ in } }
        running.withLock { $0 = other }
        await #expect(throws: CancellationError.self) { try await other.value }
        #expect(mounted.attached.withLock { $0 } == 1)
        try expectNothingChanged(mounted)
    }

    @Test func removesWhatACrashLeft() async throws {
        let images = SampleImages(try volume()), updates = try folder.folder("updates"), old = try folder.folder("updates/volume")
        try Data("half".utf8).write(to: updates.appending(path: "update.dmg"))
        try Data("x".utf8).write(to: old.appending(path: "file"))
        try await preparer(images).prepare(release) { _ in }.discard()
        #expect(images.ejected.withLock { $0 } == 2 && !exists(updates))
        await UpdatePreparer.cleanUp(updates, images)
        #expect(images.ejected.withLock { $0 } == 2)
    }

    /// With the tools of macOS, which a sandbox blocks: MAKISQL_TEST_DISK_IMAGE=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAKISQL_TEST_DISK_IMAGE"] != nil)) func withARealDiskImage() async throws {
        let source = try volume(), file = folder.url.appending(path: "sample.dmg"), system = SystemDiskImages()
        try FileManager.default.createSymbolicLink(at: source.appending(path: "Applications"), withDestinationURL: URL(filePath: "/Applications"))
        #expect(await Tool.run("/usr/sbin/diskutil", ["image", "create", "from", "--volumeName", "Maki", source.path, file.path]))
        let data = try Data(contentsOf: file), updates = folder.url.appending(path: "with space/updates", directoryHint: .isDirectory)
        let preparer = UpdatePreparer(source: SampleSource(image: data), images: system, rules: .sample(), checkImage: { _ in }, installed: installed, folder: updates)
        let update = try await preparer.prepare(Release(version: version("0.2.0"), size: data.count)) { _ in }
        #expect(SampleApp.version(of: update.app) == "0.2.0" && !exists(updates))
        // In place, from the folder that macOS chose.
        try Replacement(installed: installed, update: update, rules: .sample()).perform {}
        #expect(SampleApp.version(of: installed) == "0.2.0" && !exists(update.app.deletingLastPathComponent()))
        // An app that runs from the disk image.
        let mounted = folder.url.appending(path: "mounted", directoryHint: .isDirectory)
        #expect(await system.attach(file, at: mounted) && Volume.starts(at: mounted))
        #expect(Installation(app: mounted.appending(path: "Maki.app"), team: Team("ABCDE12345")).obstacle == .onDiskImage)
        #expect(await system.eject(mounted) && !Volume.starts(at: mounted))
        // The way for a macOS without the new tool.
        #expect(await Tool.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mounted.path, file.path]) && exists(mounted.appending(path: "Maki.app")))
        #expect(await system.eject(mounted) && !Volume.starts(at: mounted))
        #expect(await !system.attach(source.appending(path: "Maki.app/Contents/Info.plist"), at: mounted))
    }
}
