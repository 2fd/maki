import DBCore
import Foundation

/// What a downloaded app has to be before it can take the place of this one (UPD-5, UPD-6).
public struct AppRules: Sendable {
    var signature: SignatureCheck
    var identifier = AppIdentity.bundleIdentifier
    var current: ReleaseVersion
    var system = ProcessInfo.processInfo.operatingSystemVersion

    init(signature: SignatureCheck, current: ReleaseVersion) { (self.signature, self.current) = (signature, current) }

    public init(team: Team, current: ReleaseVersion) { self.init(signature: .app(team: team), current: current) }

    var withoutNetwork: AppRules {
        var rules = self
        rules.signature = signature.withoutNetwork
        return rules
    }

    /// - Parameter version: the one that was announced. An old release is also well signed, and its known problems would come back with it.
    func check(_ app: URL, is version: ReleaseVersion) throws(UpdateError) {
        // A link would have the signature of what it points to.
        guard Self.kind(app) == .typeDirectory else { throw .noAppInImage }
        // First: until then nothing in it can be believed.
        try signature.check(app)
        guard let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier else { throw .incomplete }
        guard info["CFBundleShortVersionString"] as? String == version.description else { throw .wrongVersion }
        guard version > current else { throw .notNewer }
        if let needed = info["LSMinimumSystemVersion"] as? String, !Self.runs(needed, on: system) { throw .needsNewerSystem(needed) }
        // The link that the user installed points at the second one, by its path (CLI-6).
        for executable in ["MacOS/Maki", "Helpers/\(AppIdentity.cliName)"] {
            let path = app.appending(path: "Contents/\(executable)")
            guard Self.kind(path) == .typeRegular, FileManager.default.isExecutableFile(atPath: path.path(percentEncoded: false)) else { throw .incomplete }
        }
    }

    /// Of the file itself, also when it is a link. A path that ends with “/” would be the one of what the link points to, and a `URL` often does.
    static func kind(_ url: URL) -> FileAttributeType? {
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }

    static func runs(_ needed: String, on system: OperatingSystemVersion) -> Bool {
        let parts = needed.split(separator: ".").map { Int($0) }
        guard (1...3).contains(parts.count), !parts.contains(nil) else { return false }
        let numbers = parts.compactMap(\.self) + [0, 0]
        return (numbers[0], numbers[1], numbers[2]) <= (system.majorVersion, system.minorVersion, system.patchVersion)
    }
}
