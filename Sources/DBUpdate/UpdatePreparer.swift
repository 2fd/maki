import DBCore
import Foundation

/// A new version that passed every check and waits, in a private folder of the volume of the old one, to take its place.
public struct PreparedUpdate: Sendable, Hashable {
    public let app: URL
    public let version: ReleaseVersion

    public init(app: URL, version: ReleaseVersion) { (self.app, self.version) = (app, version) }

    /// Its folder is only for it. If there is something else inside, it stays.
    public func discard() {
        try? FileManager.default.removeItem(at: app)
        rmdir(app.deletingLastPathComponent().path(percentEncoded: false))
    }
}

/// Downloads a release and checks it. It never touches the app that is installed.
public struct UpdatePreparer: Sendable {
    public enum Step: Sendable, Hashable {
        /// From 0 to 1.
        case downloading(Double)
        case checking
    }

    let source: any ReleaseSource
    let images: any DiskImageOpening
    let rules: AppRules
    let checkImage: @Sendable (URL) throws -> Void
    let installed: URL
    /// For the download and the disk image. Only one process of the app exists, so what it finds there is what a crash left.
    let folder: URL
    /// A new folder in the volume of an app.
    var makeStaging: @Sendable (URL) throws -> URL = { try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: $0, create: true) }

    init(source: any ReleaseSource, images: any DiskImageOpening, rules: AppRules, checkImage: @escaping @Sendable (URL) throws -> Void, installed: URL, folder: URL) {
        (self.source, self.images, self.rules, self.checkImage, self.installed, self.folder) = (source, images, rules, checkImage, installed, folder)
    }

    public init(source: any ReleaseSource, installed: URL, team: Team, current: ReleaseVersion, folder: URL) {
        self.init(source: source, images: SystemDiskImages(), rules: AppRules(team: team, current: current), checkImage: { try SignatureCheck.diskImage(team: team).check($0) },
                  installed: installed, folder: folder)
    }

    public func prepare(_ release: Release, onStep: @escaping @Sendable (Step) -> Void) async throws -> PreparedUpdate {
        await Self.cleanUp(folder, images)
        do {
            let update = try await stage(release, onStep)
            await Self.cleanUp(folder, images)
            return update
        } catch {
            await Self.cleanUp(folder, images)
            throw error is CancellationError || Task.isCancelled ? CancellationError() : UpdateError.wrap(error)
        }
    }

    private func stage(_ release: Release, _ onStep: @escaping @Sendable (Step) -> Void) async throws -> PreparedUpdate {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let image = folder.appending(path: "update.dmg"), volume = Self.volume(in: folder)
        onStep(.downloading(0))
        try await source.download(release, to: image) { onStep(.downloading($0)) }
        try Task.checkCancellation()
        onStep(.checking)
        // The signature of the disk image too, before the system reads what is inside.
        try await onDisk { [checkImage] in
            try Checksum.check(image, against: release)
            try checkImage(image)
        }
        try Task.checkCancellation()
        guard await images.attach(image, at: volume) else { throw UpdateError.unreadableImage }
        try Task.checkCancellation()
        let staging = try makeStaging(installed)
        let update = PreparedUpdate(app: staging.appending(path: "\(AppIdentity.appName).app", directoryHint: .isDirectory), version: release.version)
        do {
            // The copy is what gets checked and what gets installed: a volume could give another content the second time.
            try await onDisk { [rules] in
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path(percentEncoded: false))
                let app = volume.appending(path: "\(AppIdentity.appName).app")
                guard AppRules.kind(app) == .typeDirectory else { throw UpdateError.noAppInImage }
                try FileManager.default.copyItem(at: app, to: update.app)
                try rules.check(update.app, is: release.version)
            }
            try Task.checkCancellation()
        } catch {
            update.discard()
            throw error
        }
        return update
    }

    /// Ejects the disk image and deletes the download, of now or of a run that ended in the middle.
    public static func cleanUp(_ folder: URL, _ images: any DiskImageOpening = SystemDiskImages()) async {
        guard AppRules.kind(folder) != nil else { return }
        let volume = volume(in: folder)
        // Deleting goes into whatever is mounted, so what cannot be ejected is left for the next time.
        if AppRules.kind(volume) != nil, await !images.eject(volume) { return }
        try? await onDisk { try FileManager.default.removeItem(at: folder) }
    }

    private static func volume(in folder: URL) -> URL { folder.appending(path: "volume", directoryHint: .isDirectory) }
}
