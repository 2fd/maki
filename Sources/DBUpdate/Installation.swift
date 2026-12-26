import DBCore
import Foundation

/// The copy of the app that is running, and whether it can replace itself (UPD-7).
public struct Installation: Sendable {
    /// Why the user has to install the update by hand. None of them is solved with a password: an updater that asks for it teaches to give it.
    public enum Obstacle: Sendable, Hashable, CaseIterable {
        /// There is no developer to compare with.
        case unsigned
        /// macOS runs a temporary copy, because the app is still where the browser left it.
        case translocated
        case onDiskImage
        case notWritable
        /// Where two folders cannot change places in one step.
        case unsupportedVolume
    }

    public let app: URL
    public let team: Team?

    public init(app: URL, team: Team?) { (self.app, self.team) = (app.resolvingSymlinksInPath(), team) }

    public static func current() -> Installation { Installation(app: Bundle.main.bundleURL, team: .ofThisApp()) }

    public var obstacle: Obstacle? {
        let path = app.path(percentEncoded: false)
        // First what the user can solve by moving the app.
        if path.contains("/AppTranslocation/") { return .translocated }
        if Volume.isDiskImage(app) { return .onDiskImage }
        guard team != nil else { return .unsigned }
        // Moving a folder somewhere else also changes the folder itself.
        guard app.pathExtension == "app", [path, app.deletingLastPathComponent().path(percentEncoded: false)].allSatisfy(FileManager.default.isWritableFile) else { return .notWritable }
        let canSwap = try? app.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey]).volumeSupportsSwapRenaming
        return canSwap == true ? nil : .unsupportedVolume
    }
}

extension Installation.Obstacle {
    public var explanation: String {
        let app = AppIdentity.appName
        return switch self {
        case .unsigned: "This copy of \(app) has no Developer ID signature to compare the update with, so you have to install it yourself."
        case .translocated: "macOS runs \(app) from a temporary copy. Move it to the Applications folder, and open it from there."
        case .onDiskImage: "\(app) runs from its disk image. Move it to the Applications folder, and open it from there."
        case .notWritable: "You can’t change the folder where \(app) is, so you have to install the update yourself."
        case .unsupportedVolume: "The disk where \(app) is can’t replace it safely, so you have to install the update yourself."
        }
    }
}
