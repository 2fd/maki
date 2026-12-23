import Foundation

/// The environment for a helper program such as `ssh`.
///
/// An app started from Finder or the Dock has only the system folders in its `PATH`, and `ssh` runs a `ProxyCommand` with a shell
/// that does not read the user's profile. Without more folders, commands that work in Terminal are not found (ENG-2).
enum HelperEnvironment {
    /// The system folders, for a process that was started without `PATH`.
    private static let minimum = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    /// Homebrew on Apple silicon, Homebrew on Intel and MacPorts.
    private static let packageManagers = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]

    /// - Parameter systemFolder: Has the files that Terminal takes its `PATH` from: `paths` and the contents of `paths.d`.
    static func variables(from inherited: [String: String] = ProcessInfo.processInfo.environment,
                          systemFolder: URL = URL(filePath: "/etc", directoryHint: .isDirectory)) -> [String: String] {
        var folders = (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
        if folders.isEmpty { folders = minimum }
        // Added at the end, because users can write in some of these folders: a program there must not replace one of the system.
        for folder in packageManagers + configuredFolders(in: systemFolder) where !folders.contains(folder) { folders.append(folder) }
        return inherited.merging(["PATH": folders.joined(separator: ":")]) { $1 }
    }

    private static func configuredFolders(in systemFolder: URL) -> [String] {
        let extra = systemFolder.appending(path: "paths.d", directoryHint: .isDirectory)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: extra.path)) ?? []).sorted()
        return ([systemFolder.appending(path: "paths")] + names.map { extra.appending(path: $0) }).flatMap { file in
            ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).map(String.init)
        }.filter { $0.hasPrefix("/") && !$0.contains(":") }
    }
}
