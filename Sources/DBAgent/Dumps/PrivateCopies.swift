import CryptoKit
import DBCore
import Darwin
import Foundation
import Synchronization
import System

/// Takes a copy of a file that is about to be restored, so that what is inspected, shown and approved is what runs, although the original
/// changes (DMP-6).
///
/// A copy loses its name as soon as it is open: no other process can open it, and it goes away with its last descriptor, also if the
/// app ends without warning.
public final class PrivateCopies: Sendable {
    /// Reading a file of this size already takes some minutes, before the user can see what it has.
    public static let maximumBytes: Int64 = 200_000_000_000
    /// Space that a copy leaves free, because macOS works badly on a full disk.
    static let reserve: Int64 = 2_000_000_000
    private static let chunk = 1 << 20

    private let folder: URL
    private let maximumBytes: Int64
    private let freeSpace: @Sendable (_ folder: String) -> Int64
    private let clones: Bool
    /// What the copies in progress still have to write.
    private let promised = Mutex(Int64(0))
    /// Held while a copy has a name.
    private let naming = Mutex(())

    /// - Parameter folder: only for this. Everything else in it is deleted.
    public convenience init(folder: URL) { self.init(folder: folder, maximumBytes: Self.maximumBytes) }

    init(folder: URL, maximumBytes: Int64, clones: Bool = true, freeSpace: @escaping @Sendable (_ folder: String) -> Int64 = PrivateCopies.freeSpace) {
        self.folder = folder
        self.maximumBytes = maximumBytes
        self.clones = clones
        self.freeSpace = freeSpace
    }

    /// Deletes what a crash could leave. Call it when the app starts.
    public func removeLeftovers() {
        naming.withLock { _ in
            var status = stat()
            guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { Self.delete(path + "/" + name) }
        }
    }

    /// Copies all of `file`, whatever its position is, which stays the same. Cancelling the task stops it.
    ///
    /// Throws `DBError.file`, or `CancellationError`.
    public func copy(_ file: FileDescriptor) async throws -> PrivateCopy {
        try await blockingWork { [self] isCancelled in try makeCopy(of: file.rawValue, isCancelled) }
    }

    // MARK: -

    private var path: String { folder.path(percentEncoded: false).trimmingSuffix("/") }

    private func makeCopy(of source: Int32, _ isCancelled: () -> Bool) throws -> PrivateCopy {
        var before = stat()
        guard fstat(source, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw DBError.file("It is not a regular file.") }
        let size = before.st_size
        guard size <= maximumBytes else {
            throw DBError.file("The file has \(Self.bytes(size)), and \(AppIdentity.appName) restores files of up to \(Self.bytes(maximumBytes)).")
        }
        do { try ListeningSocket.securePrivateFolder(path) } catch { throw DBError.file("There is no safe place for a copy of the file.") }

        if clones, let clone = try clone(source, before) {
            return PrivateCopy(clone, size: size, sha256: try Self.transfer(from: clone.file.rawValue, to: nil, size, isCancelled))
        }
        try promised.withLock { promised in
            guard size <= freeSpace(path) - promised - Self.reserve else { throw Self.noSpace }
            promised += size
        }
        defer { promised.withLock { $0 -= size } }
        let copy = nameless { name in Darwin.open(name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard let copy else { throw DBError.file("The file could not be copied: \(Self.reason(errno)).") }
        let sha256 = try Self.transfer(from: source, to: copy.file.rawValue, size, isCancelled)
        // A clone is of one moment. This took a while.
        var after = stat()
        guard fstat(source, &after) == 0, after.st_size == size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { throw Self.isChanging }
        lseek(copy.file.rawValue, 0, SEEK_SET)
        return PrivateCopy(copy, size: size, sha256: sha256)
    }

    /// Takes no time and no space on the same volume. `nil` where the disk cannot do it.
    private func clone(_ source: Int32, _ status: stat) throws -> OwnedDescriptor? {
        // The contents of these are only in iCloud, and reading the file brings them.
        guard status.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let clone = nameless { name in
            guard fclonefileat(source, AT_FDCWD, name, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return -1 }
            // It has the permissions of the original, which may not let anyone read it.
            Self.unprotect(name)
            return Darwin.open(name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard let clone else { return nil }
        var cloned = stat()
        guard fstat(clone.file.rawValue, &cloned) == 0, cloned.st_size == status.st_size else { throw Self.isChanging }
        return clone
    }

    /// Opens a new file and takes its name away. `nil` when `open` fails, with the reason in `errno`.
    private func nameless(_ open: (_ name: String) -> Int32) -> OwnedDescriptor? {
        naming.withLock { _ in
            let name = path + "/" + UUID().uuidString
            let descriptor = open(name), code = errno
            Self.delete(name)
            errno = code
            return descriptor >= 0 ? OwnedDescriptor(descriptor) : nil
        }
    }

    private static func delete(_ name: String) {
        if unlink(name) != 0, errno == EPERM {
            unprotect(name)
            unlink(name)
        }
    }

    /// A locked file cannot be deleted, and its clone is locked too.
    private static func unprotect(_ name: String) {
        var status = stat()
        guard lstat(name, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if status.st_flags & locks != 0 { lchflags(name, status.st_flags & ~locks) }
        chmod(name, 0o600)
    }

    /// Reads `size` bytes, writes them if there is where, and returns their SHA-256.
    private static func transfer(from source: Int32, to target: Int32?, _ size: Int64, _ isCancelled: () -> Bool) throws -> String {
        var hash = SHA256(), position = Int64(0)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        while position < size {
            guard !isCancelled() else { throw CancellationError() }
            let count = pread(source, buffer.baseAddress, min(buffer.count, Int(size - position)), position)
            guard count >= 0 else {
                if errno == EINTR { continue }
                throw DBError.file("The file could not be read: \(reason(errno)).")
            }
            guard count > 0 else { throw isChanging }
            let part = UnsafeRawBufferPointer(rebasing: buffer[..<count])
            hash.update(bufferPointer: part)
            if let target {
                do { _ = try FileDescriptor(rawValue: target).writeAll(part) } catch {
                    throw error as? Errno == .noSpace ? noSpace : DBError.file("The copy of the file could not be written.")
                }
            }
            position += Int64(count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static let freeSpace: @Sendable (String) -> Int64 = { folder in
        var status = statfs()
        guard statfs(folder, &status) == 0 else { return 0 }
        return Int64(clamping: UInt64(status.f_bavail).multipliedReportingOverflow(by: UInt64(status.f_bsize)).partialValue)
    }

    private static let noSpace = DBError.file("There is not enough space on the disk for a copy of the file.")
    private static let isChanging = DBError.file("The file changed while it was read. Try again when nothing writes to it.")
    private static func reason(_ code: Int32) -> String { String(cString: strerror(code)) }
    private static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US"))) }
}

/// A file that only this process can read, and that nobody can change. It has no name, so it can only be used through its descriptor, and
/// it is gone when this goes away.
public final class PrivateCopy: Sendable {
    public let size: Int64
    /// In hexadecimal.
    public let sha256: String
    private let owner: OwnedDescriptor

    /// Valid only while this object is. Its position belongs to whoever has the copy.
    public var file: FileDescriptor { owner.file }

    init(_ owner: OwnedDescriptor, size: Int64, sha256: String) {
        self.owner = owner
        self.size = size
        self.sha256 = sha256
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}
