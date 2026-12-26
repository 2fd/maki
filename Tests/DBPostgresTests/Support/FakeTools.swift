@testable import DBPostgres
import DBCore
import Foundation
import Synchronization
import System

/// A new folder that is deleted with this object.
final class TemporaryFolder: Sendable {
    let path: String

    init() throws {
        let root = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        // With a short name: the temporary folder of macOS is already half of what the path of a socket can have.
        guard var template = URL(filePath: root).appending(path: "dbq.XXXXXX").path(percentEncoded: false).cString(using: .utf8), mkdtemp(&template) != nil else {
            throw TestFailure("There is no temporary folder.")
        }
        path = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func write(_ name: String, _ data: Data, isExecutable: Bool = false) throws {
        let file = "\(path)/\(name)"
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // Without a second file: a sandbox can forbid the atomic writes of Foundation.
        let descriptor = try FileDescriptor.open(FilePath(file), .writeOnly, options: [.create, .truncate], permissions: isExecutable ? [.ownerReadWriteExecute] : [.ownerReadWrite])
        _ = try descriptor.closeAfter { try descriptor.writeAll(data) }
    }

    func text(_ name: String) -> String? { FileManager.default.contents(atPath: "\(path)/\(name)").map { String(decoding: $0, as: UTF8.self) } }

    /// Open for reading and writing, and deleted with the folder.
    func file(_ name: String = "dump", _ data: Data = Data()) throws -> FileDescriptor {
        try write(name, data)
        return try FileDescriptor.open(FilePath("\(path)/\(name)"), .readWrite)
    }
}

/// Programs that say that they are `pg_dump` and `pg_restore`, and do what a test wants.
final class FakeTools: Sendable {
    let folder: TemporaryFolder
    let listener = PairListener()

    /// - Parameter script: Of a shell, for everything but `--version`. What it writes in `$0.x` can be read later.
    init(version: String = "17.5 (Homebrew)", script: String = FakeTools.waiting) throws {
        folder = try TemporaryFolder()
        for tool in ["pg_dump", "pg_restore"] { try Self.write(tool, version: version, script: script, in: folder, "bin") }
    }

    static func write(_ tool: String, version: String, script: String = "exit 0", in folder: TemporaryFolder, _ place: String) throws {
        let source = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo "\(tool) (PostgreSQL) \(version)"; exit 0; fi
            \(script)
            """
        try folder.write("\(place)/\(tool)", Data(source.utf8), isExecutable: true)
    }

    /// Notes how it was called, and then ends when the test says so and as it says.
    static let waiting = """
        printf '%s\\n' "$@" > "$0.arguments"
        env > "$0.environment"
        pwd > "$0.folder"
        echo $$ > "$0.process.new"; mv "$0.process.new" "$0.process"
        while [ ! -f "$0.end" ]; do sleep 0.02; done
        . "$0.end"
        """

    /// A script that starts when the program has already been in the connection with the app. See `attend`.
    static func connected(_ script: String) -> String {
        """
        echo $$ > "$0.process.new"; mv "$0.process.new" "$0.process"
        while [ ! -f "$0.attended" ]; do sleep 0.02; done
        \(script)
        """
    }

    /// Makes the connection of a program that has a script of `connected`, and says goodbye. A script cannot do it by itself.
    func attend(_ tool: String = "pg_dump") async throws {
        let client = ToolClient(try listener.connect(as: try await process(of: tool)))
        try await client.start()
        try await client.send("X")
        try folder.write("bin/\(tool).attended", Data())
    }

    var tools: DBPostgres.PostgresTools {
        DBPostgres.PostgresTools(folders: ["\(folder.path)/bin"], temporaryFolder: folder.path) { [listener] in listener }
    }

    func arguments(of tool: String = "pg_dump") -> [String] { folder.text("bin/\(tool).arguments")?.split(separator: "\n").map(String.init) ?? [] }

    /// Waits until the program runs.
    func process(of tool: String = "pg_dump") async throws -> pid_t {
        for _ in 0..<2000 {
            if let process = folder.text("bin/\(tool).process").flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) { return process }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure("\(tool) did not start")
    }

    /// - Parameter script: The last thing that it does.
    func end(_ tool: String = "pg_dump", _ script: String = "exit 0") throws {
        try folder.write("bin/\(tool).ending", Data(script.utf8))
        // In one step, because the program is looking for it.
        guard rename("\(folder.path)/bin/\(tool).ending", "\(folder.path)/bin/\(tool).end") == 0 else { throw TestFailure("rename") }
    }
}

extension DBPostgres.PostgresTools {
    /// The ones that this Mac has, over TCP.
    static func real() throws -> DBPostgres.PostgresTools {
        let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        return DBPostgres.PostgresTools(folders: standardFolders, temporaryFolder: folder) { try LoopbackListener() }
    }
}

/// Everything that a dump or a restore said about its progress.
final class ProgressLog: Sendable {
    private let entries = Mutex<[DumpProgress]>([])
    var all: [DumpProgress] { entries.withLock { $0 } }
    var handler: DumpProgressHandler { { progress in self.entries.withLock { $0.append(progress) } } }
}

extension FileDescriptor {
    var contents: Data {
        get throws { try DumpReader(self).readAll() }
    }
}

extension DumpReader {
    func readAll() throws -> Data {
        var data = Data()
        while case let part = try read(upTo: 1 << 20), !part.isEmpty { data += part }
        return data
    }
}
