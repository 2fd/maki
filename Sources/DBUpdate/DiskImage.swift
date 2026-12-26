import DiskArbitration
import Foundation

/// Opens disk images. Tests, which cannot in a sandbox, have others.
public protocol DiskImageOpening: Sendable {
    /// Shows its files in `folder`, which does not exist yet.
    func attach(_ image: URL, at folder: URL) async -> Bool
    func eject(_ folder: URL) async -> Bool
}

/// With the tools of macOS.
///
/// `hdiutil` is deprecated since macOS 27, and `diskutil image` is new in macOS 26. So the new one goes first, and the old one is for a system
/// whose `diskutil` does not have these options.
public struct SystemDiskImages: DiskImageOpening {
    public init() {}

    public func attach(_ image: URL, at folder: URL) async -> Bool {
        let (image, folder) = (image.path(percentEncoded: false), folder.path(percentEncoded: false))
        if await Tool.run("/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", folder, image]) { return true }
        return await Tool.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", folder, image])
    }

    public func eject(_ folder: URL) async -> Bool {
        let path = folder.path(percentEncoded: false)
        for attempt in 1...3 {
            guard Volume.starts(at: folder) else { return true }
            if await Tool.run("/usr/sbin/diskutil", attempt < 3 ? ["eject", path] : ["eject", "force", path], limit: .seconds(20)) { return true }
            // Spotlight or an antivirus may be looking at it.
            try? await Task.sleep(for: .milliseconds(500))
        }
        return !Volume.starts(at: folder)
    }
}

enum Volume {
    /// Whether another volume is mounted at that folder.
    static func starts(at folder: URL) -> Bool {
        // Not with `resolvingSymlinksInPath`, which hides the `/private` of `/private/tmp` that the volume has in its name.
        guard let path = realpath(folder.path(percentEncoded: false), nil) else { return false }
        defer { free(path) }
        return mountPoint(of: folder) == String(cString: path)
    }

    /// Whether the volume of a file is a disk image, also one where it could write.
    static func isDiskImage(_ url: URL) -> Bool {
        guard let session = DASessionCreate(nil), let mountPoint = mountPoint(of: url),
              let disk = DADiskCreateFromVolumePath(nil, session, URL(filePath: mountPoint, directoryHint: .isDirectory) as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        return description[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image"
    }

    private static func mountPoint(of url: URL) -> String? {
        var info = statfs()
        guard statfs(url.path(percentEncoded: false), &info) == 0 else { return nil }
        return withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
