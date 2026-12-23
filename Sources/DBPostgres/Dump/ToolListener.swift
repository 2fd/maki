import Darwin
import DBCore
import Foundation

/// Where a tool connects to this app, instead of to the server. The tests have other ones: in a sandbox, no Unix socket can listen.
protocol ToolListener: Sendable {
    /// For `--host` and `--port`.
    var host: String { get }
    var port: Int { get }
    /// The next connection, and the process that made it. It can be any process of the user.
    func accept() async throws -> (socket: LocalSocket, process: pid_t?)
    /// Nobody else can connect after this.
    func close()
}

/// A Unix socket in a new folder that only the user can open.
final class UnixToolListener: ToolListener {
    /// The tools look for a file with this number.
    private static let standardPort = 5432
    /// One byte is for the zero at the end.
    static let maximumPath = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    /// What the socket adds to the path of its folder.
    private static let suffix = "/dbq.XXXXXX/.s.PGSQL.\(standardPort)"

    let host: String
    let port = standardPort
    private let path: String
    private let descriptor: Int32

    /// - Parameter folder: Where to make the one of the socket. Only the tests change it.
    init(in folder: String = UnixToolListener.privateFolder()) throws(DBError) {
        guard var template = "\(folder.hasSuffix("/") ? folder : "\(folder)/")dbq.XXXXXX".cString(using: .utf8), mkdtemp(&template) != nil else {
            throw Self.failure
        }
        // `mkdtemp` makes it with mode 0700.
        host = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        path = "\(host)/.s.PGSQL.\(Self.standardPort)"
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        // From here on, `deinit` cleans up, also when this throws. To close the socket twice would close something else.
        guard path.utf8.count <= Self.maximumPath else {
            throw .connection("The path of the temporary folder is too long for a socket: \(folder)")
        }
        guard descriptor >= 0, Self.bind(descriptor, to: path) == 0, chmod(path, 0o600) == 0, listen(descriptor, 8) == 0 else { throw Self.failure }
        LocalSocket.configure(descriptor)
    }

    deinit {
        close()
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func accept() async throws -> (socket: LocalSocket, process: pid_t?) {
        while true {
            let client = Darwin.accept(descriptor, nil, nil)
            if client >= 0 {
                let socket = LocalSocket(client)
                return (socket, socket.peer)
            }
            switch errno {
            case EAGAIN: try await LocalSocket.wait(for: .read, on: descriptor)
            // Whoever knocked has already left.
            case EINTR, ECONNABORTED: continue
            default: throw Self.failure
            }
        }
    }

    func close() { Self.remove(path, in: host) }

    private static func remove(_ path: String, in folder: String) {
        unlink(path)
        rmdir(folder)
    }

    private static let failure = DBError.connection("The temporary socket for the tools of PostgreSQL could not be created.")

    /// The folder of the app, where it already is. A program that runs in a sandbox can usually write in the temporary folder and not in this
    /// one, and whoever takes the place of the socket gets everything that a tool sends.
    static func privateFolder(_ folder: String = AppIdentity.supportDirectory.path(percentEncoded: false)) -> String {
        let folder = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        var status = stat()
        guard folder.utf8.count + suffix.utf8.count <= maximumPath, lstat(folder, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid(),
              status.st_mode & 0o022 == 0, access(folder, W_OK) == 0 else { return temporaryFolder }
        return folder
    }

    /// The one that macOS gives to each user. Not `NSTemporaryDirectory`, which can be a shared folder in some environments.
    static var temporaryFolder: String {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let length = buffer.withUnsafeMutableBytes { confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress?.assumingMemoryBound(to: CChar.self), $0.count) }
        return length > 1 && length <= buffer.count ? String(decoding: buffer[..<(length - 1)], as: UTF8.self) : NSTemporaryDirectory()
    }

    private static func bind(_ descriptor: Int32, to path: String) -> Int32 {
        var address = sockaddr_un()
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
    }
}
