import DBCore
import DBLanguage
import Foundation
import System
@testable import DBMongo

/// Archives written by hand from the description of the format in `common/archive` of the MongoDB Database Tools
/// (https://github.com/mongodb/mongo-tools/tree/master/common/archive) and from bsonspec.org. Nothing here comes from the code under test.
enum ArchiveBytes {
    static let magic: [UInt8] = [0x6D, 0xE2, 0x99, 0x81]
    static let end: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]

    static func little(_ number: some FixedWidthInteger) -> [UInt8] {
        (0..<number.bitWidth / 8).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) }
    }

    // MARK: BSON

    static func document(_ elements: [UInt8]...) -> [UInt8] {
        let content = elements.flatMap(\.self)
        return little(Int32(4 + content.count + 1)) + content + [0]
    }
    static func string(_ key: String, _ value: String) -> [UInt8] { [0x02] + key.utf8 + [0] + little(Int32(value.utf8.count + 1)) + value.utf8 + [0] }
    static func bool(_ key: String, _ value: Bool) -> [UInt8] { [0x08] + key.utf8 + [0, value ? 1 : 0] }
    static func int32(_ key: String, _ value: Int32) -> [UInt8] { [0x10] + key.utf8 + [0] + little(value) }
    static func int64(_ key: String, _ value: UInt64) -> [UInt8] { [0x12] + key.utf8 + [0] + little(value) }

    // MARK: Archive

    static func header(server: String = "7.0.14", version: String = "0.1") -> [UInt8] {
        document(int32("concurrent_collections", 4), string("version", version), string("server_version", server), string("tool_version", "100.10.0"))
    }
    static func collection(_ name: String, in database: String = "shop", type: String = "collection", metadata: String? = nil) -> [UInt8] {
        document(string("db", database), string("collection", name), string("metadata", metadata ?? Self.metadata(name, type: type)), int32("size", 0),
                 string("type", type))
    }
    /// As mongodump 100.10 writes it.
    static func metadata(_ name: String, type: String = "collection", options: String? = nil, indexes: [String] = []) -> String {
        let identity = #"{"v":{"$numberInt":"2"},"key":{"_id":{"$numberInt":"1"}},"name":"_id_"}"#
        let list = (type == "collection" ? [identity] : []) + indexes
        return "{" + (options.map { #""options":\#($0),"# } ?? "") + #""indexes":[\#(list.joined(separator: ","))],"uuid":"5cf17a1ee9b94d0bb5a5b2d8bfa3a0c7","#
            + #""collectionName":"\#(name)","type":"\#(type)"}"#
    }
    static func block(_ name: String, in database: String = "shop", _ documents: [[UInt8]]) -> [UInt8] {
        document(string("db", database), string("collection", name), bool("EOF", false), int64("CRC", 0)) + documents.flatMap(\.self) + end
    }
    static func finish(_ name: String, in database: String = "shop", _ documents: [[UInt8]] = [], checksum: UInt64? = nil) -> [UInt8] {
        document(string("db", database), string("collection", name), bool("EOF", true), int64("CRC", checksum ?? crc64(documents.flatMap(\.self)))) + end
    }
    static func prelude(_ collections: [UInt8]..., header: [UInt8]? = nil) -> [UInt8] {
        magic + (header ?? Self.header()) + collections.flatMap(\.self) + end
    }

    // MARK: Reading

    /// The names of the blocks of an archive that `mongorestore` would not find in its list: “namespace not declared in archive prelude”.
    /// From `CreateDemux` in `common/archive/demultiplexer.go`: before MongoDB 8.3, a time series is declared with the name of its buckets.
    static func undeclaredBlocks(_ bytes: [UInt8]) throws -> [String] {
        var position = magic.count
        func next() throws -> MongoDocument? {
            guard bytes[position..<position + 4] != end[...] else { position += 4; return nil }
            let size = bytes[position..<position + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
            defer { position += size }
            return try BSONDecoder.document(bytes[position..<position + size])
        }
        let version = try next()?["server_version"]?.stringValue?.split(separator: ".").compactMap { Int($0) } ?? []
        let hasRawData = !version.lexicographicallyPrecedes([8, 3])
        var declared: Set<String> = [], undeclared: [String] = []
        while let collection = try next() {
            let name = collection["collection"]?.stringValue ?? ""
            declared.insert(collection["type"] == "timeseries" && !hasRawData ? "system.buckets.\(name)" : name)
        }
        while position < bytes.count {
            let name = try next()?["collection"]?.stringValue ?? ""
            if !declared.contains(name) { undeclared.append(name) }
            while try next() != nil {}
        }
        return undeclared
    }

    /// As the definition says: polynomial 0x42F0E1EBA9EA3693 of ECMA-182, reflected.
    static func crc64(_ bytes: [UInt8]) -> UInt64 {
        var crc = UInt64.max
        for byte in bytes { crc = remainders[Int(UInt8(truncatingIfNeeded: crc) ^ byte)] ^ crc >> 8 }
        return ~crc
    }

    private static let remainders: [UInt64] = (0..<256).map { byte in
        (0..<8).reduce(UInt64(byte)) { crc, _ in crc & 1 == 1 ? crc >> 1 ^ 0xC96C_5795_D787_0F42 : crc >> 1 }
    }
}

/// A file without a name: it disappears with its descriptor.
final class ScratchFile: Sendable {
    let descriptor: FileDescriptor

    init(_ content: [UInt8] = []) throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let path = FilePath("\(folder)/dbmongo-\(UUID().uuidString)")
        descriptor = try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        unlink(path.string)
        try descriptor.writeAll(content)
        try descriptor.seek(offset: 0, from: .start)
    }

    deinit { try? descriptor.close() }

    var content: [UInt8] {
        get throws {
            let size = Int(try descriptor.seek(offset: 0, from: .end))
            var bytes = [UInt8](repeating: 0, count: size)
            var read = 0
            while read < size { read += try bytes[read...].withUnsafeMutableBytes { try descriptor.read(fromAbsoluteOffset: Int64(read), into: $0) } }
            return bytes
        }
    }

    var reader: DumpReader { get throws { try DumpReader(descriptor) } }
}
