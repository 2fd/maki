import DBCore
import Foundation

/// Files that people take for a dump that this app can read, and what to do with each one. SQL has no signature, so everything that is
/// not here is read as SQL, where an error would only talk about lines and quotes.
enum ForeignFile {
    private static let compressed: [(signature: [UInt8], name: String, tool: String)] = [
        ([0x1F, 0x8B], "gzip", "gunzip"),
        (Array("BZh".utf8), "bzip2", "bunzip2"),
        ([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], "xz", "unxz"),
        ([0x28, 0xB5, 0x2F, 0xFD], "Zstandard", "zstd -d"),
        ([0x04, 0x22, 0x4D, 0x18], "LZ4", "lz4 -d"),
        ([0x50, 0x4B, 0x03, 0x04], "zip", "unzip"),
    ]

    /// `nil` if it can be SQL.
    /// - Parameter head: The first bytes of the file, up to 64 KB.
    static func explanation(for head: Data) -> String? {
        let head = [UInt8](head)
        if let format = compressed.first(where: { head.starts(with: $0.signature) }) {
            return "The file is compressed with \(format.name). Decompress it first, for example with “\(format.tool)” in Terminal, and restore what comes out."
        }
        if isTar(head) { return tar(head) }
        if head.starts(with: "REDIS".utf8), head.dropFirst(5).prefix(4).allSatisfy({ (0x30...0x39).contains($0) }) {
            return "It is a snapshot of a Redis server (RDB). Only a server can load it, when it starts. Load it there and make a dump of that server."
        }
        if isSQLiteLog(head) { return "It is a part of a database of SQLite, which SQLite writes next to it. Choose the file of the database itself." }
        // `SQLScriptReader` explains UTF-16, which has a zero in each letter.
        if head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) { return nil }
        if isBSON(head) {
            return "It is one collection of a dump of mongodump in a folder. Make the dump in one file, with “mongodump --archive=file”, or restore it with mongorestore."
        }
        // The tools write a zero byte in another way, also inside binary values.
        if head.contains(0) { return "The file is not a dump that \(AppIdentity.appName) can read. \(known)" }
        return text(head)
    }

    private static let known = "It reads SQL files, database files of SQLite, the custom format of pg_dump, archives of mongodump, and .redisdump files."

    /// `-wal` and `-journal`. https://www.sqlite.org/fileformat2.html
    private static func isSQLiteLog(_ head: [UInt8]) -> Bool {
        head.starts(with: [0x37, 0x7F, 0x06, 0x82]) || head.starts(with: [0x37, 0x7F, 0x06, 0x83]) || head.starts(with: [0xD9, 0xD5, 0x05, 0xF9, 0x20, 0xA1, 0x63, 0xD7])
    }

    // MARK: Archives of files

    private static func isTar(_ head: [UInt8]) -> Bool { head.count >= 512 && head[257..<262].elementsEqual("ustar".utf8) }

    private static func tar(_ head: [UInt8]) -> String {
        head.starts(with: "toc.dat\0".utf8)
            ? "It is a dump in the tar format of pg_dump. Only the custom format can be restored: make the dump with “pg_dump --format=custom”."
            : "It is a tar archive. Extract it first, for example with “tar -xf” in Terminal, and restore the dump that it has inside."
    }

    /// A document, whose length comes first and whose fields have a type and a name. Text cannot start this way.
    private static func isBSON(_ head: [UInt8]) -> Bool {
        guard head.count > 6 else { return false }
        let length = head.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        // The largest document that a server stores, and a bit more.
        guard (5...17 << 20).contains(length), (0x01...0x13).contains(head[4]), let nameEnd = head[5...].firstIndex(of: 0), nameEnd > 5 else { return false }
        return length > head.count || head[length - 1] == 0
    }

    // MARK: Text

    private static func text(_ head: [UInt8]) -> String? {
        let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
        let spaces: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        // No statement starts with any of these.
        switch head.dropFirst(head.starts(with: mark) ? mark.count : 0).first(where: { !spaces.contains($0) }) {
        case UInt8(ascii: "{"), UInt8(ascii: "["): return "The file has JSON, not a dump. \(known)"
        case UInt8(ascii: "<"): return "The file has XML or HTML, not a dump. \(known)"
        default: return nil
        }
    }
}
