import DBCore
import Foundation
import System

/// A new file that only the user can open. It is gone with this object, so whoever uses its descriptor or its path has to keep the object too.
final class TemporaryFile: Sendable {
    let file: FileDescriptor
    /// Only for one with a name.
    let path: String
    private let isNamed: Bool

    /// - Parameter isNamed: For a tool that takes nothing but a path. Without a name, nobody can open it again.
    init(in folder: String, isNamed: Bool = false) throws(DBError) {
        guard var template = "\(folder)/dbq.XXXXXX".cString(using: .utf8) else { throw Self.failure }
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw Self.failure }
        file = FileDescriptor(rawValue: descriptor)
        path = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        self.isNamed = isNamed
        if !isNamed { unlink(path) }
    }

    deinit {
        if isNamed { unlink(path) }
        try? file.close()
    }

    /// Reads it from its start.
    func read<Value>(_ body: (DumpReader) throws -> Value) throws -> Value { try body(DumpReader(file)) }

    /// Leaves only this in it.
    func replaceContents(with parts: Data...) throws(DBError) {
        guard ftruncate(file.rawValue, 0) == 0 else { throw Self.failure }
        var offset = Int64(0)
        do {
            for part in parts { offset += Int64(try part.withUnsafeBytes { try file.writeAll(toAbsoluteOffset: offset, $0) }) }
        } catch {
            throw Self.failure
        }
    }

    private static let failure = DBError.file("A temporary file could not be written.")
}
