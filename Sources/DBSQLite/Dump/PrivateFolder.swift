import DBCore
import Darwin
import Foundation
import System

/// A folder that only this user can open, for the copies that a dump and a restore need. It goes away with everything in it.
final class PrivateFolder {
    private let path: String

    init(in parent: URL) throws(DBError) {
        var template = Array(parent.appending(path: "\(AppIdentity.bundleIdentifier)-XXXXXX").path(percentEncoded: false).utf8CString)
        guard mkdtemp(&template) != nil else { throw .file("A private folder for the copy could not be made: \(String(cString: strerror(errno))).") }
        // Without links, because SQLite follows none for a copy of a database.
        guard let canonical = realpath(template, nil) else { throw .file("A private folder for the copy could not be found: \(String(cString: strerror(errno))).") }
        defer { free(canonical) }
        path = String(cString: canonical)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    /// An empty file with the permissions `0600`.
    func makeFile(_ name: String) throws -> String {
        let file = self.path(name)
        do {
            try FileDescriptor.open(file, .writeOnly, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite).close()
        } catch let error as Errno {
            throw DBError.file("A private copy could not be made: \(error.description).")
        }
        return file
    }

    /// For a file that does not exist: `VACUUM INTO` of macOS refuses even an empty one. The folder is what keeps others out.
    func path(_ name: String) -> String { "\(path)/\(name)" }

    /// Bytes for new files.
    var available: Int64? {
        var disk = statfs()
        guard statfs(path, &disk) == 0 else { return nil }
        let free = Int64(clamping: disk.f_bavail.multipliedReportingOverflow(by: UInt64(disk.f_bsize)).partialValue)
        // macOS deletes copies and caches when somebody needs their space, and only this counts them.
        let values = try? URL(filePath: path, directoryHint: .isDirectory).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return max(free, values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    func check(space needed: Int64) throws {
        guard let available, available < needed else { return }
        throw DBError.file("The private copy needs \(byteCount(needed)), and the disk of the temporary files has only \(byteCount(available)) free.")
    }
}

/// Copies between a file of the app and the descriptor of a dump, in pieces.
enum FileCopy {
    private static let pieceSize = 1 << 20

    /// - Parameter onPiece: Gets how much there is until now. It stops the copy when it throws.
    static func write(_ path: String, to output: DumpWriter, onPiece: (Int64) throws -> Void) throws {
        try withDescriptor(path, .readOnly) { file in
            let input = try DumpReader(file)
            while true {
                let piece = try input.read(upTo: pieceSize)
                guard !piece.isEmpty else { return }
                try output.write(piece)
                try onPiece(input.offset)
            }
        }
    }

    /// The position of `input` stays as it is.
    static func read(_ input: DumpReader, into path: String, onPiece: (Int64) throws -> Void) throws {
        try withDescriptor(path, .writeOnly) { file in
            let input = try DumpReader(input.file), output = DumpWriter(file)
            while true {
                let piece = try input.read(upTo: pieceSize)
                guard !piece.isEmpty else { break }
                try output.write(piece)
                try onPiece(input.offset)
            }
            try output.flush()
        }
    }

    private static func withDescriptor(_ path: String, _ mode: FileDescriptor.AccessMode, _ body: (FileDescriptor) throws -> Void) throws {
        let file: FileDescriptor
        do { file = try FileDescriptor.open(path, mode) } catch let error as Errno { throw DBError.file("A private copy could not be opened: \(error.description).") }
        do { try body(file) } catch { try? file.close(); throw error }
        do { try file.close() } catch let error as Errno { throw DBError.file("A private copy could not be written: \(error.description).") }
    }
}
