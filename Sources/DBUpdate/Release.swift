import DBCore
import Foundation

/// A version that can be downloaded. Its addresses are made here from its number, and not taken from what the server says (UPD-2).
public struct Release: Sendable, Hashable {
    public let version: ReleaseVersion
    /// Bytes of the disk image, according to the list.
    public let size: Int
    /// As the list has it. `nil` if it has none.
    let digest: String?

    init(version: ReleaseVersion, size: Int, digest: String? = nil) {
        (self.version, self.size, self.digest) = (version, size, digest)
    }

    public var page: URL { Self.pages.appending(path: "tag/v\(version)") }
    var image: URL { Self.pages.appending(path: "download/v\(version)/\(Self.imageName(version))") }

    public static let pages = URL(string: "https://github.com/\(AppIdentity.repository)/releases")!
    /// The last ones are enough: nobody publishes 30 drafts and pre-releases after a release.
    static let list = URL(string: "https://api.github.com/repos/\(AppIdentity.repository)/releases?per_page=30")!
    static func imageName(_ version: ReleaseVersion) -> String { "maki-\(version)-arm64.dmg" }
}

/// The list of releases of GitHub. Whoever can publish there can write anything in it.
enum ReleaseList {
    /// Far from the size of the app, which is under 20 MB.
    static let largestImage = 500 << 20

    /// The newest release that has the app and is newer than `current`.
    static func newest(in list: Data, after current: ReleaseVersion) throws(UpdateError) -> Release? {
        // Any other thing, as the object with an error, is not a list without news.
        guard let entries = try? JSONDecoder().decode([Lossy<Entry>].self, from: list) else { throw .unreadableList }
        return entries.compactMap { $0.value.flatMap(release) }.filter { $0.version > current }.max { $0.version < $1.version }
    }

    private static func release(_ entry: Entry) -> Release? {
        guard !entry.draft, !entry.prerelease, entry.tag_name.hasPrefix("v"), let version = ReleaseVersion(String(entry.tag_name.dropFirst())),
              // While the workflow works, or if Apple rejected it, a release has no app.
              let asset = entry.assets.compactMap(\.value).first(where: { $0.name == Release.imageName(version) && $0.state ?? "uploaded" == "uploaded" }),
              (1...largestImage).contains(asset.size) else { return nil }
        return Release(version: version, size: asset.size, digest: asset.digest)
    }

    private struct Entry: Decodable {
        let tag_name: String
        let draft, prerelease: Bool
        let assets: [Lossy<Asset>]
    }

    private struct Asset: Decodable {
        let name: String
        let size: Int
        let digest: String?
        let state: String?
    }

    /// One bad element does not hide the others.
    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: any Decoder) { value = try? Value(from: decoder) }
    }
}
