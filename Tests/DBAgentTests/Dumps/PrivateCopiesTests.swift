import CryptoKit
import DBCore
import Darwin
import Foundation
import System
import Testing
@testable import DBAgent

/// DMP-6: what is shown is what is restored.
struct PrivateCopiesTests {
    private let sources = TemporaryFolder().create(), folder = TemporaryFolder()

    private func copies(maximumBytes: Int64 = 10_000_000, clones: Bool, freeSpace: Int64 = .max / 2) -> PrivateCopies {
        PrivateCopies(folder: folder.url, maximumBytes: maximumBytes, clones: clones) { _ in freeSpace }
    }

    private func contents(_ copy: PrivateCopy) throws -> Data {
        var data = Data(count: Int(copy.size) + 10)
        let count = try data.withUnsafeMutableBytes { try copy.file.read(fromAbsoluteOffset: 0, into: $0) }
        return data.prefix(count)
    }

    private func message(_ body: () async throws -> some Any) async -> String? {
        do { _ = try await body() } catch { return (error as? DBError)?.localizedDescription ?? "\(error)" }
        return nil
    }

    /// With the clone of APFS, and with the copy for the other disks.
    @Test(arguments: [true, false]) func aCopyDoesNotFollowTheOriginal(clones: Bool) async throws {
        let text = String(repeating: "INSERT INTO t VALUES (1);\n", count: 100_000)
        let source = try OpenFile(sources.path + "dump.sql", text, O_RDWR)
        try source.file.seek(offset: 100, from: .start)
        let copy = try await copies(clones: clones).copy(source.file)
        #expect(copy.size == text.utf8.count)
        #expect(copy.sha256 == SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
        #expect(try source.file.seek(offset: 0, from: .current) == 100)

        try source.file.writeAll(toAbsoluteOffset: 0, Data("DROP TABLE t;".utf8))
        unlink(source.path)
        #expect(try contents(copy) == Data(text.utf8))
        #expect(try copy.file.seek(offset: 0, from: .current) == 0)
    }

    /// No other process can open it, and nothing is left if the app crashes.
    @Test(arguments: [true, false]) func aCopyHasNoName(clones: Bool) async throws {
        let source = try OpenFile(sources.path + "dump.sql", "x", O_RDONLY)
        let copy = try await copies(clones: clones).copy(source.file)
        var status = stat()
        #expect(fstat(copy.file.rawValue, &status) == 0 && status.st_nlink == 0)
        #expect(fcntl(copy.file.rawValue, F_GETFD) == FD_CLOEXEC)
        #expect(folder.names == [])
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
    }

    /// The clone of a locked file is locked, and one that nobody can read stays that way.
    @Test func theProtectionOfTheOriginalIsNotCopied() async throws {
        let source = try OpenFile(sources.path + "dump.sql", "x", O_RDONLY)
        #expect(chmod(source.path, 0) == 0 && chflags(source.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(source.path, 0) }
        let copy = try await copies(clones: true).copy(source.file)
        #expect(try contents(copy) == Data("x".utf8))
        #expect(folder.names == [])
    }

    @Test(arguments: [true, false]) func anEmptyFileIsAFile(clones: Bool) async throws {
        let source = try OpenFile(sources.path + "empty", "", O_RDONLY)
        let copy = try await copies(clones: clones).copy(source.file)
        #expect(copy.size == 0 && copy.sha256.hasPrefix("e3b0c44298fc1c14"))
    }

    @Test(arguments: [true, false]) func tooLargeFilesAreRefused(clones: Bool) async throws {
        // It takes no space: nothing was written in it.
        let source = try OpenFile(sources.path + "huge", "", O_RDWR)
        #expect(ftruncate(source.file.rawValue, 300_000_000_000) == 0)
        let folder = folder.url
        #expect(await message { try await PrivateCopies(folder: folder).copy(source.file) } == "The file has 300 GB, and \(AppIdentity.appName) restores files of up to 200 GB.")
        #expect(await message { try await copies(clones: clones).copy(source.file) }?.hasSuffix("up to 10 MB.") == true)
        #expect(self.folder.names == nil)
    }

    @Test func aCopyLeavesFreeSpace() async throws {
        let source = try OpenFile(sources.path + "dump.sql", String(repeating: "x", count: 1_000), O_RDONLY)
        #expect(await message { try await copies(clones: false, freeSpace: PrivateCopies.reserve + 999).copy(source.file) } == "There is not enough space on the disk for a copy of the file.")
        #expect(folder.names == [])
        let enough = copies(clones: false, freeSpace: PrivateCopies.reserve + 1_000)
        // The space that one took in the accounts comes back at the end.
        for _ in 0..<3 { _ = try await enough.copy(source.file) }
        // A clone does not need it.
        _ = try await copies(clones: true, freeSpace: 0).copy(source.file)
    }

    /// Each one alone would fit.
    @Test func copiesAtTheSameTimeShareTheSpace() async throws {
        let source = try OpenFile(sources.path + "huge", "", O_RDWR)
        #expect(ftruncate(source.file.rawValue, 2_000_000_000) == 0)
        let questions = Counter()
        let copies = PrivateCopies(folder: folder.url, maximumBytes: .max, clones: false) { _ in
            questions.next()
            return PrivateCopies.reserve + 3_000_000_000
        }
        let first = Task { try await copies.copy(source.file) }
        try await eventually("the first one started") { questions.value == 1 }
        #expect(await message { try await copies.copy(source.file) } == "There is not enough space on the disk for a copy of the file.")
        first.cancel()
        _ = await first.result
    }

    /// Another program is still writing it.
    @Test(arguments: [2_000, 1_000, 10]) func aFileThatChangesIsNotADumpYet(_ size: Int64) async throws {
        let source = try OpenFile(sources.path + "dump.sql", String(repeating: "x", count: 1_000), O_RDWR)
        // The question about the free space comes right before the copy.
        let copies = PrivateCopies(folder: folder.url, maximumBytes: .max, clones: false) { _ in
            _ = try? source.file.writeAll(toAbsoluteOffset: 0, Data("y".utf8))
            ftruncate(source.file.rawValue, size)
            return .max / 2
        }
        #expect(await message { try await copies.copy(source.file) } == "The file changed while it was read. Try again when nothing writes to it.")
        #expect(folder.names == [])
    }

    @Test func whatIsNotAFileIsRefused() async throws {
        let pipe = Witness()
        defer { close(pipe.writing) }
        #expect(await message { try await copies(clones: true).copy(FileDescriptor(rawValue: pipe.reading)) } == "It is not a regular file.")
        #expect(await message { try await copies(clones: true).copy(FileDescriptor(rawValue: -1)) } == "It is not a regular file.")
        let source = try OpenFile(sources.path + "dump.sql", "x", O_WRONLY)
        #expect(await message { try await copies(clones: false).copy(source.file) } == "The file could not be read: Bad file descriptor.")
        #expect(folder.names == [])
    }

    @Test func cancellingStopsIt() async throws {
        let source = try OpenFile(sources.path + "huge", "", O_RDWR), folder = folder.url
        #expect(ftruncate(source.file.rawValue, 150_000_000_000) == 0)
        let started = ContinuousClock.now
        let copying = Task { try await PrivateCopies(folder: folder).copy(source.file) }
        try await Task.sleep(for: .milliseconds(50))
        copying.cancel()
        await #expect(throws: CancellationError.self) { try await copying.value }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(self.folder.names == [])
    }

    /// What a crash left between the creation of a file and the loss of its name.
    @Test func leftoversAreDeleted() async throws {
        let copies = copies(clones: true)
        copies.removeLeftovers()
        #expect(folder.names == nil)
        _ = folder.create()
        for name in ["a", "b"] { try Data("old".utf8).write(to: folder.url.appending(path: name)) }
        #expect(chflags(folder.path + "b", UInt32(UF_IMMUTABLE)) == 0)
        copies.removeLeftovers()
        #expect(folder.names == [])
    }

    /// Another folder has files of the user.
    @Test func aLinkInThePlaceOfTheFolderIsNotFollowed() async throws {
        try Data("mine".utf8).write(to: sources.url.appending(path: "notes"))
        #expect(symlink(sources.path, String(folder.path.dropLast())) == 0)
        let copies = copies(clones: true), source = try OpenFile(sources.path + "dump.sql", "x", O_RDONLY)
        copies.removeLeftovers()
        #expect(await message { try await copies.copy(source.file) } == "There is no safe place for a copy of the file.")
        #expect(sources.names == ["dump.sql", "notes"])
        unlink(String(folder.path.dropLast()))
    }
}
