import DBCore
import Darwin
import Foundation
import System

/// The file that a dump is written to. It has its last name only when it is complete (DMP-4), and it is deleted if that never happens.
///
/// All of it goes through the folder as it was at the start, so a path that changes meanwhile leads nowhere else.
final class PartialFile {
    private static let suffix = ".partial"

    private let path: String
    private let name: String
    private let replacesFile: Bool
    private let folder: OwnedDescriptor
    private let owner: OwnedDescriptor
    private let synchronize: (Int32) -> SystemError?
    private var isPending = true

    var file: FileDescriptor { owner.file }

    init(at path: String, replacesFile: Bool, synchronize: @escaping (Int32) -> SystemError?) throws(Failure) {
        // `NSString` would take away the slash at the end, and that one says that it is a folder.
        let cut = path.utf8.lastIndex(of: UInt8(ascii: "/")).map { path.utf8.index(after: $0) } ?? path.startIndex
        let name = String(path[cut...]), parent = cut == path.startIndex ? "." : String(path[..<cut])
        guard !["", ".", ".."].contains(name), !path.utf8.contains(0) else { throw Self.failure("“\(path)” is not the name of a file.") }
        let folder = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw Self.failure("The folder of “\(path)” could not be opened: \(SystemError(code: errno).message).") }
        self.folder = OwnedDescriptor(folder)
        self.path = path
        self.name = name
        self.replacesFile = replacesFile
        self.synchronize = synchronize

        var status = stat()
        if fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            guard status.st_mode & S_IFMT == S_IFREG else { throw Self.failure("“\(path)” already exists, and it is not a file.") }
            guard replacesFile else { throw Self.failure(Self.exists(path)) }
        }
        let descriptor = openat(folder, name + Self.suffix, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw Self.failure(errno == EEXIST ? "“\(path)\(Self.suffix)” already exists. Another dump may be writing it. If not, delete it."
                : "“\(path)\(Self.suffix)” could not be created: \(SystemError(code: errno).message).")
        }
        owner = OwnedDescriptor(descriptor)
    }

    deinit { discard() }

    /// Gives the file its name, and returns its whole path.
    func finish() throws(Failure) -> String {
        // The name has to come after the contents, also if the Mac loses its power now. A disk in the network may say only here that it is
        // full, for what the app wrote too. The ones that cannot do it are not to blame.
        var error = synchronize(owner.file.rawValue)
        while error?.code == EINTR { error = synchronize(owner.file.rawValue) }
        if let error, error.code != EINVAL, error.code != ENOTSUP {
            discard()
            throw Self.failure("“\(path)” could not be written to the disk: \(error.message). The dump was deleted.", .fileError)
        }
        guard isOurs else { throw Self.failure("“\(path)\(Self.suffix)” was moved or replaced while the dump was written.", .fileError) }
        try rename()
        isPending = false
        return owner.path ?? path
    }

    func discard() {
        guard isPending else { return }
        isPending = false
        if isOurs { unlinkat(folder.file.rawValue, name + Self.suffix, 0) }
    }

    private func rename() throws(Failure) {
        let folder = folder.file.rawValue, partial = name + Self.suffix
        if replacesFile {
            guard renameat(folder, partial, folder, name) == 0 else { throw Self.unnamed(path, errno) }
            return
        }
        if renameatx_np(folder, partial, folder, name, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP || errno == EINVAL else { throw Self.unnamed(path, errno) }
        // Disks that cannot do it in one step, such as most of the ones for other systems. Whoever creates the name first has it.
        let place = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard place >= 0 else { throw Self.unnamed(path, errno) }
        close(place)
        guard renameat(folder, partial, folder, name) == 0 else {
            let code = errno
            unlinkat(folder, name, 0)
            throw Self.unnamed(path, code)
        }
    }

    private var isOurs: Bool {
        var named = stat(), opened = stat()
        return fstatat(folder.file.rawValue, name + Self.suffix, &named, AT_SYMLINK_NOFOLLOW) == 0 && fstat(owner.file.rawValue, &opened) == 0
            && named.st_dev == opened.st_dev && named.st_ino == opened.st_ino
    }

    private static func exists(_ path: String) -> String { "“\(path)” already exists. Use another name, or --force to replace it." }

    private static func unnamed(_ path: String, _ code: Int32) -> Failure {
        code == EEXIST ? failure("“\(path)” appeared while the dump was written. The dump was deleted, because without --force nothing is replaced.", .fileError)
            : failure("The dump was complete, but it could not get the name “\(path)”: \(SystemError(code: code).message). It was deleted.", .fileError)
    }

    private static func failure(_ message: String, _ code: AgentErrorCode = .invalidFile) -> Failure { Failure(AgentError(code, message)) }
}

extension OwnedDescriptor {
    /// Where the kernel has it, without links.
    var path: String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(file.rawValue, F_GETPATH, &buffer) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

/// The file of a restore.
enum DumpFile {
    static func open(_ path: String) throws(Failure) -> OwnedDescriptor {
        // Opening a pipe would wait for somebody to write to it.
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw failure("“\(path)” could not be read: \(SystemError(code: errno).message).") }
        let file = OwnedDescriptor(descriptor)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw failure("“\(path)” is not a file.") }
        return file
    }

    private static func failure(_ message: String) -> Failure { Failure(AgentError(.invalidFile, message)) }
}
