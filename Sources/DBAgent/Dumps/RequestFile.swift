import DBCore
import Darwin
import System

/// The file of a dump or a restore. The requester opened it and passed its descriptor, so the app never opens a path that an agent wrote
/// (D11). What is said about it comes from the kernel, never from the message.
struct RequestFile: Sendable {
    enum Use: Sendable { case toWrite, toRead }

    let path: String
    let size: Int64
    private let use: Use
    private let identity: Identity
    private let owner: OwnedDescriptor

    private struct Identity: Equatable { var device: dev_t, number: ino_t }

    var file: FileDescriptor { owner.file }

    /// Throws `AgentError` when it is not a file for that use.
    init(_ owner: OwnedDescriptor, for use: Use) async throws {
        self = try await blockingWork { _ in try RequestFile(checking: owner, for: use) }
    }

    private init(checking owner: OwnedDescriptor, for use: Use) throws(AgentError) {
        let descriptor = owner.file.rawValue
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw AgentError(.invalidFile, "The file must be a regular one, not a folder, a pipe or a device.")
        }
        let flags = fcntl(descriptor, F_GETFL), mode = flags & O_ACCMODE
        guard flags >= 0, flags & O_EVTONLY == 0, mode == O_RDWR || mode == (use == .toWrite ? O_WRONLY : O_RDONLY) else {
            throw AgentError(.invalidFile, use == .toWrite ? "The file is not open for writing." : "The file is not open for reading.")
        }
        // What was there would be mixed with the dump, or lost.
        guard use == .toRead || status.st_size == 0 else { throw AgentError(.invalidFile, "The file for a dump must be empty.") }
        identity = Identity(device: status.st_dev, number: status.st_ino)
        guard let path = Self.path(of: descriptor, identity, links: status.st_nlink) else {
            throw AgentError(.invalidFile, "The file was moved or deleted while it was open.")
        }
        self.path = path
        size = status.st_size
        self.use = use
        self.owner = owner
    }

    /// Whether it is still in the place that the user saw and, for a dump, empty.
    func isUnchanged() async -> Bool {
        guard let now = try? await RequestFile(owner, for: use) else { return false }
        return now.path == path && now.identity == identity
    }

    /// Deletes a dump that did not end. Its requester deletes the file too, unless it ended first.
    func empty() async { _ = try? await blockingWork { [owner] _ in ftruncate(owner.file.rawValue, 0) } }

    /// The kernel also answers with the last name of a file that has none any more, and there may be another file by now.
    private static func path(of descriptor: Int32, _ identity: Identity, links: nlink_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard links > 0, buffer.withUnsafeMutableBytes({ fcntl(descriptor, F_GETPATH, $0.baseAddress!) }) == 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        var named = stat()
        guard lstat(buffer, &named) == 0 else {
            // macOS can keep this app out of a folder where the requester may work. The path is right all the same.
            return errno == EPERM || errno == EACCES ? path : nil
        }
        return Identity(device: named.st_dev, number: named.st_ino) == identity ? path : nil
    }
}
