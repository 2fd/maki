import DBCore
import Foundation

public enum CommandLineToolError: Error, Sendable, Hashable {
    /// Something that this app did not put there has the name of the tool.
    case occupied(String)
    case notWritable(String)
    /// macOS runs the app from a temporary copy, so the link would break.
    case appNotInstalled
    case failed(String)
}

extension CommandLineToolError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .occupied(let path): "\(path) already exists and doesn’t belong to \(AppIdentity.appName). Nothing was changed."
        case .notWritable(let folder): "You can’t write in \(folder). Choose another folder."
        case .appNotInstalled: "Move \(AppIdentity.appName) to the Applications folder first, and open it from there."
        case .failed(let reason): reason
        }
    }
}

/// Puts a symbolic link to the CLI of the app in a folder of the user (CLI-6). It never touches a file that is not such a link.
public struct CommandLineTool: Sendable {
    public enum Status: Sendable, Hashable {
        case missing
        case installed
        /// A link to another copy of this app, for example one that was moved.
        case outdated
        case occupied
    }

    /// The executable inside the app.
    public let executable: URL
    public let name: String

    public init(executable: URL, name: String = AppIdentity.cliName) {
        self.executable = executable
        self.name = name
    }

    public func status(in folder: URL) -> Status {
        let path = link(in: folder)
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard info.st_mode & S_IFMT == S_IFLNK, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return .occupied }
        let source = executable.path(percentEncoded: false)
        if target == source { return .installed }
        return Self.pathInBundle(target).map { $0 == Self.pathInBundle(source) } == true ? .outdated : .occupied
    }

    /// Creates the folder if it does not exist.
    public func install(in folder: URL) throws(CommandLineToolError) {
        let source = executable.path(percentEncoded: false)
        guard !source.contains("/AppTranslocation/") else { throw .appNotInstalled }
        guard FileManager.default.isExecutableFile(atPath: source) else { throw .failed("\(name) is missing from the app. Install \(AppIdentity.appName) again.") }
        let folderPath = folder.path(percentEncoded: false)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw .notWritable(folderPath) }
        switch status(in: folder) {
        case .installed: return
        case .occupied: throw .occupied(link(in: folder))
        case .outdated: try remove(from: folder)
        case .missing: break
        }
        // It fails if anything has that name, so nothing can be overwritten.
        guard symlink(source, link(in: folder)) == 0 else { throw error(errno, folder) }
    }

    public func remove(from folder: URL) throws(CommandLineToolError) {
        switch status(in: folder) {
        case .missing: return
        case .occupied: throw .occupied(link(in: folder))
        case .installed, .outdated: guard unlink(link(in: folder)) == 0 else { throw error(errno, folder) }
        }
    }

    private func link(in folder: URL) -> String { folder.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false) }

    private func error(_ code: Int32, _ folder: URL) -> CommandLineToolError {
        switch code {
        case EACCES, EPERM, EROFS: .notWritable(folder.path(percentEncoded: false))
        case EEXIST: .occupied(link(in: folder))
        default: .failed(String(cString: strerror(code)))
        }
    }

    /// `Maki.app/Contents/…/makisql`, wherever the app is.
    private static func pathInBundle(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        return parts.lastIndex { $0.hasSuffix(".app") }.map { parts[$0...].joined(separator: "/") }
    }
}
