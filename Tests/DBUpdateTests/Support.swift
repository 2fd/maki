import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBUpdate

/// A folder that goes away with the test.
final class TemporaryFolder {
    let url: URL
    init() throws {
        // `temporaryDirectory` ignores TMPDIR, which is the only one that a sandbox lets write.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        url = base.appending(path: "update-\(UUID().uuidString)", directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit {
        chmod(url.path, 0o700)
        try? FileManager.default.removeItem(at: url)
    }

    func folder(_ name: String) throws -> URL {
        let folder = url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Everything that is left, but for what is inside of an app.
    var contents: [String] { get throws { try FileManager.default.subpathsOfDirectory(atPath: url.path).filter { !$0.contains(".app/") }.sorted() } }
}

func version(_ text: String) -> ReleaseVersion { ReleaseVersion(text)! }
func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// An app with the shape of Maki that does nothing, with a signature without a certificate.
enum SampleApp {
    /// Signing is slow, and many programs at once would hold every thread of the tests. So each kind is signed once, and copied.
    private static let samples = Mutex<[String: URL]>([:])
    private static let shelf: URL = {
        atexit { try? FileManager.default.removeItem(at: SampleApp.shelf) }
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        return URL(filePath: base, directoryHint: .isDirectory).appending(path: "update-samples-\(getpid())", directoryHint: .isDirectory)
    }()

    static func make(_ version: String, at app: URL, identifier: String = AppIdentity.bundleIdentifier, needs system: String = "26.0", isSigned: Bool = true,
                     withTool: Bool = true) throws {
        let sample = try samples.withLock { samples in
            let key = "\(version) \(identifier) \(system) \(isSigned) \(withTool)"
            if let sample = samples[key] { return sample }
            let sample = shelf.appending(path: "\(samples.count)/Maki.app", directoryHint: .isDirectory)
            try build(version, at: sample, identifier: identifier, needs: system, isSigned: isSigned, withTool: withTool)
            samples[key] = sample
            return sample
        }
        try FileManager.default.copyItem(at: sample, to: app)
    }

    private static func build(_ version: String, at app: URL, identifier: String, needs system: String, isSigned: Bool, withTool: Bool) throws {
        for folder in ["MacOS", "Helpers", "Resources"] {
            try FileManager.default.createDirectory(at: app.appending(path: "Contents/\(folder)"), withIntermediateDirectories: true)
        }
        let info = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version, "CFBundleExecutable": "Maki", "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": system]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appending(path: "Contents/Info.plist"))
        try Data("icon of \(version)".utf8).write(to: app.appending(path: "Contents/Resources/AppIcon.icns"))
        let main = app.appending(path: "Contents/MacOS/Maki"), tool = app.appending(path: "Contents/Helpers/\(AppIdentity.cliName)")
        for executable in withTool ? [main, tool] : [main] { try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: executable) }
        guard isSigned else {
            try sign(["--remove-signature", main.path])
            return
        }
        if withTool { try sign(["--force", "--sign", "-", "--identifier", "\(identifier).cli", tool.path]) }
        try sign(["--force", "--sign", "-", "--identifier", identifier, app.path])
    }

    static func sign(_ arguments: [String]) throws {
        // Not with `Process`: it needs a thread of the pool to say that the program ended, and tests that wait for this one can hold them all.
        var process = pid_t(), status: Int32 = 0
        var argv = (["codesign"] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        guard posix_spawn(&process, "/usr/bin/codesign", &actions, nil, &argv, environ) == 0, waitpid(process, &status, 0) == process, status == 0 else {
            throw UpdateError.file("codesign failed with \(arguments)")
        }
    }

    static func version(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }
}

extension AppRules {
    /// The real ones need a certificate of Apple, so here only the identifier counts.
    static func sample(current: String = "0.1.0") -> AppRules {
        AppRules(signature: SignatureCheck(requirement: #"identifier "\#(AppIdentity.bundleIdentifier)""#).withoutNetwork, current: DBUpdateTests.version(current))
    }
}

/// Gives a file instead of what is on GitHub.
struct SampleSource: ReleaseSource {
    var image = Data()
    var whileDownloading: @Sendable () async throws -> Void = {}
    func list() async throws -> Data { Data("[]".utf8) }
    func download(_ release: Release, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try image.write(to: file)
        progress(1)
        try await whileDownloading()
    }
}

/// “Mounts” a folder by copying it, and remembers if it was taken away again.
final class SampleImages: DiskImageOpening {
    let contents: URL?
    let attached = Mutex(0), ejected = Mutex(0)
    let onAttach: @Sendable () -> Void

    init(_ contents: URL?, onAttach: @escaping @Sendable () -> Void = {}) { (self.contents, self.onAttach) = (contents, onAttach) }

    func attach(_ image: URL, at folder: URL) async -> Bool {
        guard let contents, (try? FileManager.default.copyItem(at: contents, to: folder)) != nil else { return false }
        attached.withLock { $0 += 1 }
        onAttach()
        return true
    }

    func eject(_ folder: URL) async -> Bool {
        ejected.withLock { $0 += 1 }
        return (try? FileManager.default.removeItem(at: folder)) != nil
    }
}

