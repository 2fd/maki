import Darwin
import Foundation

public enum AgentServerError: Error, Sendable, Hashable {
    /// Another instance of the app answers on the socket.
    case alreadyRunning
    /// Something else is at that path, or other users could reach it. The text says what to look at.
    case unsafePath(String)
    case system(String)
}

extension AgentServerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: "Another instance of the app is already serving agents."
        case .unsafePath(let message), .system(let message): message
        }
    }
}

/// The socket file, inside a folder that only the user can enter (SEC-1). It closes and removes the file when it goes away.
final class ListeningSocket: Sendable {
    let descriptor: Int32
    private let path: String
    private let file: FileIdentity

    private init(descriptor: Int32, path: String, file: FileIdentity) {
        self.descriptor = descriptor
        self.path = path
        self.file = file
    }

    deinit {
        close(descriptor)
        // Another instance may have replaced it.
        if FileIdentity(path) == file { unlink(path) }
    }

    static func open(at path: String) async throws -> ListeningSocket {
        guard SocketAddress.isValid(path) else {
            throw AgentServerError.unsafePath("The path of the agent socket is longer than the \(SocketAddress.maximumPath) bytes that macOS allows: \(path)")
        }
        try securePrivateFolder((path as NSString).deletingLastPathComponent)
        try await removeStaleSocket(at: path)

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure("create the agent socket") }
        SocketDescriptor.configure(descriptor)
        guard SocketAddress.bind(descriptor, to: path) == 0 else {
            defer { close(descriptor) }
            throw errno == EADDRINUSE ? AgentServerError.alreadyRunning : failure("create the agent socket")
        }
        // Between `bind` and `chmod` only the mode of the folder protects it, which is enough.
        guard let file = FileIdentity(path) else {
            defer { close(descriptor) }
            throw failure("check the agent socket")
        }
        let listener = ListeningSocket(descriptor: descriptor, path: path, file: file)
        guard chmod(path, 0o600) == 0, Darwin.listen(descriptor, SOMAXCONN) == 0 else { throw failure("prepare the agent socket") }
        return listener
    }

    /// Creates the folder, or takes away the access of others if it was already there.
    static func securePrivateFolder(_ path: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw AgentServerError.system("Could not create the folder of the agent socket: \(error.localizedDescription)")
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw failure("check the folder of the agent socket") }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw AgentServerError.unsafePath("The folder of the agent socket is a link or belongs to another user: \(path)")
        }
        guard info.st_mode & 0o777 == 0o700 || chmod(path, 0o700) == 0 else { throw failure("protect the folder of the agent socket") }
    }

    /// A socket stays on disk when the app dies. It is removed only if it is a socket of this user and nobody answers.
    static func removeStaleSocket(at path: String) async throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            guard errno == ENOENT else { throw failure("check the agent socket") }
            return
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
            throw AgentServerError.unsafePath("Something that is not a socket of this user is in the way: \(path)")
        }
        // A live server with its queue full also refuses connections, so one refusal is not enough.
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(100)) }
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            guard probe >= 0 else { throw failure("check the agent socket") }
            defer { close(probe) }
            if SocketAddress.connect(probe, to: path) == 0 { throw AgentServerError.alreadyRunning }
            guard errno == ECONNREFUSED else {
                if errno == ENOENT { return }
                throw failure("check the agent socket")
            }
        }
        guard unlink(path) == 0 || errno == ENOENT else { throw failure("remove the old agent socket") }
    }

    private static func failure(_ action: String) -> AgentServerError {
        .system("Could not \(action): \(String(cString: strerror(errno))).")
    }
}

private struct FileIdentity: Equatable {
    let device: dev_t, number: ino_t
    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        device = info.st_dev
        number = info.st_ino
    }
}
