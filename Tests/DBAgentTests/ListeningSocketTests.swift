import DBCore
import Darwin
import Foundation
import Testing
@testable import DBAgent

/// The files of the socket (SEC-1).
struct ListeningSocketTests {
    /// A folder that goes away with the test.
    final class Folder: Sendable {
        let path: String
        init() throws {
            // Short, because the path of a socket has a limit. `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
            let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
            path = (base as NSString).appendingPathComponent("a\(UInt32.random(in: 0 ... .max))")
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }
        func item(_ name: String) -> String { path + "/" + name }
    }

    private static func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o777 : 0
    }

    /// Sandboxes may forbid Unix sockets.
    static let canBind: Bool = {
        guard let folder = try? Folder() else { return false }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        return SocketAddress.bind(descriptor, to: folder.item("s")) == 0
    }()

    @Test func theFolderIsPrivate() throws {
        let folder = try Folder()
        try ListeningSocket.securePrivateFolder(folder.item("x/y"))
        #expect(Self.mode(folder.item("x/y")) == 0o700)
        // Also when somebody opened it to others.
        #expect(chmod(folder.item("x/y"), 0o755) == 0)
        try ListeningSocket.securePrivateFolder(folder.item("x/y"))
        #expect(Self.mode(folder.item("x/y")) == 0o700)
    }

    @Test func aLinkInsteadOfTheFolderIsRefused() throws {
        let folder = try Folder()
        try FileManager.default.createDirectory(atPath: folder.item("real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.item("link"), withDestinationPath: folder.item("real"))
        #expect(throws: AgentServerError.self) { try ListeningSocket.securePrivateFolder(folder.item("link")) }
        #expect(throws: AgentServerError.self) { try ListeningSocket.securePrivateFolder("/usr/bin/true/x") }
        #expect(throws: AgentServerError.unsafePath("The folder of the agent socket is a link or belongs to another user: /usr")) {
            try ListeningSocket.securePrivateFolder("/usr")
        }
    }

    @Test func otherFilesAreNeverRemoved() async throws {
        let folder = try Folder()
        let file = folder.item("agent.sock"), target = folder.item("target")
        try Data("mine".utf8).write(to: URL(filePath: target))
        try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: target)
        await #expect(throws: AgentServerError.self) { try await ListeningSocket.removeStaleSocket(at: file) }
        await #expect(throws: AgentServerError.self) { try await ListeningSocket.removeStaleSocket(at: target) }
        #expect(FileManager.default.contents(atPath: target) == Data("mine".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file) == target)
        try await ListeningSocket.removeStaleSocket(at: folder.item("missing"))
    }

    @Test func aPathThatDoesNotFitIsExplained() async throws {
        let server = Harness().server
        let path = "/tmp/" + String(repeating: "x", count: 100)
        let error = await #expect(throws: AgentServerError.self) { try await server.start(at: path) }
        #expect(error?.localizedDescription.contains("103 bytes") == true)
        // The path that the app uses must fit, also with a long user name.
        #expect(AppIdentity.agentSocketPath.utf8.count < SocketAddress.maximumPath - 10)
    }

    @Test(.enabled(if: canBind, "this sandbox does not allow Unix sockets"))
    func servesOnARealSocket() async throws {
        let folder = try Folder()
        let path = folder.item("private/agent.sock")
        let harness = Harness(inspector: PeerInspector())
        try await harness.server.start(at: path)
        #expect(Self.mode(path) == 0o600)
        #expect(Self.mode(folder.item("private")) == 0o700)
        #expect(try await AgentClient(socketPath: path).perform(.status) == .status(.pending(0)))
        await #expect(throws: AgentServerError.alreadyRunning) { try await Harness().server.start(at: path) }
        #expect(try await AgentClient(socketPath: path).perform(.status) == .status(.pending(0)))
        await harness.server.stop()
        try await eventually("the file is gone") { !FileManager.default.fileExists(atPath: path) }
        #expect(await failure { try await AgentClient(socketPath: path).perform(.status) }?.code == .appNotRunning)
    }

    @Test(.enabled(if: canBind, "this sandbox does not allow Unix sockets"))
    func aSocketLeftByACrashIsReplaced() async throws {
        let folder = try Folder()
        let path = folder.item("agent.sock")
        let dead = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(SocketAddress.bind(dead, to: path) == 0)
        close(dead)
        let harness = Harness()
        try await harness.server.start(at: path)
        #expect(try await AgentClient(socketPath: path).perform(.status) == .status(.pending(0)))
        await harness.server.stop()
    }
}
