import Darwin
import DBCore
import Foundation

/// The programs of PostgreSQL that the user has on this Mac. They do the dumps (D10, DMP-5).
public struct PostgresTools: Sendable {
    enum Tool: String, Sendable, CaseIterable {
        case dump = "pg_dump", restore = "pg_restore"
    }

    struct Installed: Sendable, Hashable {
        let path: String
        let release: PostgresRelease
        /// For people, like `17.5`.
        let version: String
    }

    /// Homebrew, on Apple silicon and on Intel, MacPorts, Postgres.app and the installer of EDB. An asterisk is any name.
    static let standardFolders = ["/opt/homebrew", "/usr/local"].flatMap { ["\($0)/opt/postgresql*/bin", "\($0)/opt/libpq*/bin", "\($0)/bin"] }
        + ["/opt/local/lib/postgresql*/bin", "/opt/local/bin", "/Applications/Postgres.app/Contents/Versions/*/bin", "/Library/PostgreSQL/*/bin"]

    /// The oldest one that Homebrew still gives.
    private static let oldestFormula = 15, defaultFormula = 17
    /// None of them needs more than an instant.
    private static let versionLimit = Duration.seconds(10)

    private let folders: [String]
    /// For files that nobody else has to find.
    let temporaryFolder: String
    /// Opens the place where a tool connects to this app.
    let listen: @Sendable () throws -> any ToolListener

    public init() { self.init(folders: Self.standardFolders, temporaryFolder: UnixToolListener.privateFolder()) { try UnixToolListener() } }

    init(folders: [String], temporaryFolder: String, listen: @escaping @Sendable () throws -> any ToolListener) {
        // A program is never searched in `PATH` nor in the current folder.
        self.folders = folders.filter { $0.hasPrefix("/") }
        self.temporaryFolder = temporaryFolder
        self.listen = listen
    }

    /// Whether this Mac has what a dump needs, of any version. If it is too old for a server is known only after connecting to it.
    /// For a restore, see `PostgresArchive.availability`.
    public func availability() async -> DumpAvailability {
        await installed(.dump).isEmpty ? .unavailable(Self.missing(.dump, for: nil)) : .available
    }

    /// The lowest release from `minimum` on, because the output of a newer one may not work in an older server. Of that release, the newest.
    /// Without a minimum, the newest one.
    func find(_ tool: Tool, for minimum: PostgresRelease?) async throws -> Installed {
        let all = await installed(tool)
        try Task.checkCancellation()
        guard let newest = all.last else { throw DBError.unsupported(Self.missing(tool, for: minimum)) }
        guard let minimum else { return newest }
        guard let lowest = all.first(where: { $0.release >= minimum })?.release else {
            throw DBError.unsupported("""
                This needs \(tool.rawValue) \(minimum) or later, and the newest one on this Mac is \(newest.version). \(Self.advice(for: minimum))
                """)
        }
        return all.last { $0.release == lowest } ?? newest
    }

    // MARK: Messages

    private static func missing(_ tool: Tool, for release: PostgresRelease?) -> String {
        """
        \(tool.rawValue) is not on this Mac, and dumps of PostgreSQL need it. \(AppIdentity.appName) looks for it where Homebrew, MacPorts, Postgres.app \
        and the installer of EDB put it. \(advice(for: release))
        """
    }

    private static func advice(for release: PostgresRelease?) -> String {
        let version = release.map { max($0, PostgresRelease(oldestFormula)) } ?? PostgresRelease(defaultFormula)
        return "To install it, run “brew install postgresql@\(version)” in Terminal."
    }

    // MARK: Searching

    /// From the oldest to the newest.
    private func installed(_ tool: Tool) async -> [Installed] {
        let found = await withTaskGroup(of: Installed?.self) { group in
            for path in paths(of: tool) { group.addTask { await Self.identify(tool, at: path) } }
            return await group.reduce(into: [Installed]()) { if let tool = $1 { $0.append(tool) } }
        }
        return found.sorted { ($0.release, $0.release.minor, $1.path) < ($1.release, $1.release.minor, $0.path) }
    }

    private func paths(of tool: Tool) -> [String] {
        var seen: Set<String> = []
        return folders.flatMap(Self.matches).map { "\($0)/\(tool.rawValue)" }.filter { path in
            // The same program is often in several places, through links.
            FileManager.default.isExecutableFile(atPath: path) && seen.insert(URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)).inserted
        }
    }

    private static func matches(_ pattern: String) -> [String] {
        guard pattern.contains("*") else { return [pattern] }
        var found = glob_t()
        defer { globfree(&found) }
        guard glob(pattern, 0, nil, &found) == 0, let paths = found.gl_pathv else { return [] }
        return (0..<Int(found.gl_pathc)).compactMap { paths[$0].map { String(cString: $0) } }
    }

    /// `nil` if it does not answer like the tool that its name says.
    private static func identify(_ tool: Tool, at path: String) async -> Installed? {
        let output = CappedOutput(limit: 1024)
        guard let process = try? ToolProcess(path, ["--version"], output: .read { output.append($0) }) else { return nil }
        let timer = Task {
            try await Task.sleep(for: versionLimit)
            process.stop()
        }
        defer { timer.cancel() }
        guard await process.finish().isClean else { return nil }
        // “pg_dump (PostgreSQL) 17.10 (Homebrew)”
        let words = String(decoding: output.data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard words.count >= 3, words[0] == tool.rawValue, words[1] == "(PostgreSQL)", let release = PostgresRelease(words[2]) else { return nil }
        return Installed(path: path, release: release, version: String(words[2].prefix(20)))
    }
}
