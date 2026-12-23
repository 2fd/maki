import DBCore
import DBDrivers
import Foundation
import Synchronization
import System
import Testing
@testable import DBDump
@testable import DBPostgres

/// A file without a name, which nobody else can find.
final class ScratchFile: Sendable {
    let descriptor: FileDescriptor

    init(_ content: Data = Data()) throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let path = FilePath("\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/dbdump-\(UUID().uuidString)")
        descriptor = try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        unlink(path.string)
        try descriptor.writeAll(content)
        try descriptor.seek(offset: 0, from: .start)
    }

    convenience init(_ text: String) throws { try self.init(Data(text.utf8)) }

    deinit { try? descriptor.close() }

    var content: Data {
        get throws {
            let reader = try DumpReader(descriptor)
            var content = Data()
            while case let part = try reader.read(upTo: 1 << 20), !part.isEmpty { content += part }
            return content
        }
    }
    var size: Int64 { descriptor.status?.st_size ?? 0 }
    var text: String { get throws { String(decoding: try content, as: UTF8.self) } }
    var position: Int64 { get throws { try descriptor.seek(offset: 0, from: .current) } }
}

/// A folder that is deleted with this object.
final class ScratchFolder: Sendable {
    let path = "\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/dbdump-\(UUID().uuidString)"

    init() throws { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    /// A program that says that it is one of the tools of PostgreSQL.
    /// - Parameter script: Of a shell, for everything but `--version`.
    func add(tool: String, version: String, script: String = "exit 0") throws {
        let source = "#!/bin/bash\nif [ \"$1\" = \"--version\" ]; then echo \"\(tool) (PostgreSQL) \(version)\"; exit 0; fi\n\(script)\n"
        let file = try FileDescriptor.open(FilePath("\(path)/\(tool)"), .writeOnly, options: [.create, .truncate], permissions: .ownerReadWriteExecute)
        try file.closeAfter { _ = try file.writeAll(Data(source.utf8)) }
    }

    var tools: PostgresTools { PostgresTools(folders: [path], temporaryFolder: path) { try LoopbackListener() } }
}

final class ProgressLog: Sendable {
    private let entries = Mutex<[DumpProgress]>([])
    var all: [DumpProgress] { entries.withLock { $0 } }
    var handler: DumpProgressHandler { { entry in self.entries.withLock { $0.append(entry) } } }
}

/// Knows how each session was asked for. The sessions are the ones of the app.
final class WatchedSessions: SessionProviding {
    private let factory = SessionFactory(connectTimeout: .seconds(5))
    private let asked = Mutex<[SessionPurpose]>([])
    var purposes: [SessionPurpose] { asked.withLock { $0 } }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        asked.withLock { $0.append(purpose) }
        return try await factory.openSession(for: config, purpose: purpose)
    }
}

/// The driver of PostgreSQL with other tools, which the app always looks for in this Mac.
struct PostgresSessions: SessionProviding {
    let tools: PostgresTools
    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        try await PostgresSession.connect(config: config, purpose: purpose, endpoint: try #require(config.primaryHost), tlsServerName: "", connectTimeout: .seconds(5), tools: tools)
    }
}

extension DumpService {
    /// - Parameter free: Bytes in the disk.
    static func test(_ sessions: any SessionProviding, tools: PostgresTools = PostgresTools(), free: Int64? = nil, folder: URL = FileManager.default.temporaryDirectory) -> DumpService {
        DumpService(sessions: sessions, tools: tools, space: DiskSpace(available: { _ in free }, patience: .milliseconds(300)), folder: folder)
    }

    // The descriptor closes with its file, and its number would soon be of the file of another test.

    func inspect(_ file: ScratchFile) async throws -> DumpInspection {
        defer { withExtendedLifetime(file) {} }
        return try await inspect(file.descriptor)
    }

    func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: ScratchFile, progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        defer { withExtendedLifetime(file) {} }
        return try await dump(request, of: config, to: file.descriptor, progress: progress)
    }

    func restore(_ file: ScratchFile, into config: ConnectionConfig, options: RestoreOptions = RestoreOptions(), progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        defer { withExtendedLifetime(file) {} }
        return try await restore(file.descriptor, into: config, options: options, progress: progress)
    }
}

func makeConfig(_ engine: Engine, at host: HostPort = HostPort(host: "127.0.0.1", port: 1), database: String? = "shop", password: String? = nil) -> ConnectionConfig {
    ConnectionConfig(name: "Test", engine: engine, hosts: [host], username: engine.isSQL ? "ana" : nil, password: password, database: database, tls: TLSConfig(mode: .disable))
}

/// The error of an operation that must fail with a `DBError`.
func failure(_ operation: () async throws -> some Any, sourceLocation: SourceLocation = #_sourceLocation) async throws -> DBError {
    do {
        _ = try await operation()
    } catch {
        return try #require(error as? DBError, sourceLocation: sourceLocation)
    }
    Issue.record("it did not fail", sourceLocation: sourceLocation)
    throw DBError.cancelled
}

/// Polls for something that another task does.
func waitUntil(_ limit: Duration = .seconds(10), _ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("nothing happened in \(limit)", sourceLocation: sourceLocation)
}
