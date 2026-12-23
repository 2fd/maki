import DBCore
import Darwin
import Foundation
import Synchronization

/// The file of a connection, as the disk has it. Nothing here opens it: closing any descriptor of a database takes away the locks that this
/// process has on it, and then two apps can write at once (https://www.sqlite.org/howtocorrupt.html, 2.2).
struct DatabaseFile {
    struct Identity: Hashable {
        let device: dev_t
        let number: ino_t
        init(_ status: stat) { (device, number) = (status.st_dev, status.st_ino) }

        /// Of the file that is exactly at this path. `nil` if the path goes through a link, wherever it is, and if there is no regular file.
        init?(directlyAt path: String) {
            guard let status = DatabaseFile.status(directlyAt: path), status.st_mode & S_IFMT == S_IFREG else { return nil }
            self.init(status)
        }
    }

    /// Without symbolic links, as SQLite names its logs.
    let path: String
    let identity: Identity
    let size: Int64
    private let names: nlink_t
    /// The path that was given goes through a link that is not of macOS.
    private let hasLinks: Bool

    /// - Throws: `DBError.file` for what can never be a database.
    init(_ given: String) throws(DBError) {
        // With a zero byte, the disk would see another path than the one that people see.
        guard given.hasPrefix("/"), !given.utf8.contains(0) else { throw .file("The path of the file is not valid.") }
        guard let canonical = realpath(given, nil) else {
            let reason = switch errno {
            case ENOENT, ENOTDIR: "The file does not exist: \(given.printable). This app never makes one."
            case EACCES, EPERM: Self.notAllowed
            default: "The file cannot be found: \(String(cString: strerror(errno)))."
            }
            throw .file(reason)
        }
        defer { free(canonical) }
        path = String(cString: canonical)
        var status = stat()
        guard stat(path, &status) == 0 else { throw .file(errno == EACCES || errno == EPERM ? Self.notAllowed : "The file does not exist: \(given.printable). This app never makes one.") }
        // Opening a pipe would wait for ever.
        guard status.st_mode & S_IFMT == S_IFREG else { throw .file(status.st_mode & S_IFMT == S_IFDIR ? "It is a folder, not a database file." : "It is not a regular file.") }
        guard !Self.isOwn(path) else { throw .file("This file belongs to \(AppIdentity.appName) itself.") }
        identity = Identity(status)
        size = status.st_size
        names = status.st_nlink
        hasLinks = Identity(directlyAt: Self.withoutLinksOfSystem(given)) != identity
    }

    private static func status(directlyAt path: String) -> stat? {
        var status = stat()
        return fstatat(AT_FDCWD, path, &status, AT_SYMLINK_NOFOLLOW_ANY) == 0 ? status : nil
    }

    /// Nobody can change where these go.
    private static func withoutLinksOfSystem(_ path: String) -> String {
        ["/tmp/", "/var/", "/etc/"].contains(where: path.hasPrefix) ? "/private" + path : path
    }

    // MARK: For a request that somebody approves

    /// What an agent asks for is approved by the name of the connection, and so are a copy and a restore. Somebody who can only write in the folder of the file
    /// could put a link in its place, and then the app would open what they cannot (D11). The files next to it count too: with the log of
    /// another database in the place of its own, SQLite reads the rows of that one.
    func checkIsTheOnlyOne() throws(DBError) {
        guard !hasLinks else { throw .file(Self.behindLink) }
        guard names == 1 else {
            throw .file("The file has \(names) names in the disk (hard links), so it may be the database of another app. Agents, copies and restores only use a file with one name. "
                + "Make a copy of the file, and connect to the copy.")
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            guard let status = Self.status(directlyAt: path + suffix) else { continue }
            // One that somebody just deleted has no name left.
            guard status.st_mode & S_IFMT == S_IFREG, status.st_nlink <= 1 else {
                throw .file("The file “\(suffix)” next to the database is a link, or it has more than one name in the disk, so it may be of another database. Nothing was read.")
            }
        }
    }

    static let behindLink = "The path of the file goes through a link, so it may be another file than the one of the connection. Open the connection and choose the file again."

    /// It tells the file from any other that takes its place later. Not for keeping: a migration that starts over also makes another file.
    var mark: String { "\(identity.device)-\(identity.number)" }

    static let notAllowed = "macOS does not let \(AppIdentity.appName) read this file. Check its permissions, and Files & Folders in System Settings > Privacy & Security."

    /// The history of the app, of any of its channels.
    private static func isOwn(_ path: String) -> Bool {
        let folder = AppIdentity.supportDirectory.deletingLastPathComponent().resolvingSymlinksInPath().path(percentEncoded: false)
        let name = AppIdentity.bundleIdentifier.hasSuffix(".nightly") ? String(AppIdentity.bundleIdentifier.dropLast(".nightly".count)) : AppIdentity.bundleIdentifier
        return ["", ".nightly"].contains { path.hasPrefix("\(folder.hasSuffix("/") ? folder : folder + "/")\(name)\($0)/") }
    }

    /// A database that uses a log cannot be read without one, not even when it is empty. To read, SQLite makes the index of the log but not the log: the one of
    /// macOS fails instead. An app that closes the file takes away both, so most of the files of other apps are like this.
    /// - Returns: Whether it was missing and is there now.
    func makeEmptyLog() -> Bool {
        var status = stat()
        guard stat(path, &status) == 0 else { return false }
        // Never one that exists: it has changes. The permissions are the ones that SQLite gives it.
        let descriptor = Darwin.open(log, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW_ANY, status.st_mode & 0o777)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    // MARK: What people should know

    static func hasContent(_ path: String) -> Bool {
        var status = stat()
        return stat(path, &status) == 0 && status.st_size > 0
    }

    var log: String { path + "-wal" }
    var logIndex: String { path + "-shm" }
    var journal: String { path + "-journal" }

    /// Before the first use of the file.
    func notices(isWritable: Bool, isImmutable: Bool) -> [String] {
        var notices: [String] = []
        if hasLinks { notices.append("The path of the connection goes through a link. The file that is open is “\(path.printable)”.") }
        if names > 1 {
            notices.append("The file has \(names) names in the disk (hard links). Apps that open it with different names do not see the locks of each other, "
                + "and can damage it if one writes.")
        }
        if isImmutable, Self.hasContent(log) || Self.hasContent(journal) {
            notices.append("The file is open as immutable, and it has changes in a log next to it that are not shown. If an app is using it, turn that option off.")
        }
        var disk = statfs()
        if statfs(path, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) == 0 {
            notices.append("The file is in a network volume, where the locks of SQLite may not work." + (isWritable ? " Do not write while another computer uses it." : ""))
        }
        return notices
    }
}

/// The databases that this process has open now, for the code that gets a descriptor from somebody else: closing one of the same file takes away the locks
/// of these connections, in the middle of whatever they do.
enum OpenDatabases {
    private static let counts = Mutex<[DatabaseFile.Identity: Int]>([:])

    static func add(_ identity: DatabaseFile.Identity) { counts.withLock { $0[identity, default: 0] += 1 } }

    static func remove(_ identity: DatabaseFile.Identity) {
        counts.withLock { counts in
            let count = (counts[identity] ?? 0) - 1
            counts[identity] = count > 0 ? count : nil
        }
    }

    static func contains(_ identity: DatabaseFile.Identity) -> Bool { counts.withLock { $0[identity] != nil } }
}
