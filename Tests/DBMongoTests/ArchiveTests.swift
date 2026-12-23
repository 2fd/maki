import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMongo

private typealias Bytes = ArchiveBytes

struct CRC64Tests {
    /// Check value of CRC-64/XZ in https://reveng.sourceforge.io/crc-catalogue/all.htm, which is `crc64.ECMA` of Go.
    @Test func checkValue() {
        var checksum = CRC64()
        #expect(checksum.value == 0)
        checksum.update(Array("123456789".utf8))
        #expect(checksum.value == 0x995D_C9BB_DF19_39FA)
        #expect(Bytes.crc64(Array("123456789".utf8)) == 0x995D_C9BB_DF19_39FA)
    }

    @Test func anyPartition() {
        let bytes = (0..<1000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 3) }
        for size in [1, 7, 8, 9, 63, 1000] {
            var checksum = CRC64()
            for start in stride(from: 0, to: bytes.count, by: size) { checksum.update(Array(bytes[start..<min(start + size, bytes.count)])) }
            #expect(checksum.value == Bytes.crc64(bytes), "\(size)")
        }
    }
}

/// The reader, with bytes written from the description of the format.
struct ArchiveReaderTests {
    private static func note(_ number: Int32, _ text: String = "") -> [UInt8] { Bytes.document(Bytes.int32("_id", number), Bytes.string("text", text)) }

    /// Collections and the documents of each one, in the order of the events.
    private static func read(_ bytes: [UInt8]) throws -> (archive: ArchiveReader, documents: [Int: [UInt8]], ends: [Int]) {
        let file = try ScratchFile(bytes)
        defer { withExtendedLifetime(file) {} }
        var archive = try ArchiveReader(try file.reader)
        var documents: [Int: [UInt8]] = [:], ends: [Int] = []
        while let event = try archive.next() {
            switch event {
            case .documents(let position, let batch):
                #expect(batch.count > 0 && !ends.contains(position))
                documents[position, default: []] += batch.bytes
            case .end(let position): ends.append(position)
            }
        }
        return (archive, documents, ends)
    }

    @Test func aWholeArchive() throws {
        let users = [Self.note(1, "ana"), Self.note(2, "bo")], orders = [Self.note(7)]
        let bytes = Bytes.prelude(Bytes.collection("users"), Bytes.collection("empty"), Bytes.collection("orders"))
            + Bytes.block("users", users) + Bytes.finish("users", users) + Bytes.block("empty", []) + Bytes.finish("empty")
            + Bytes.block("orders", orders) + Bytes.finish("orders", orders)
        let (archive, documents, ends) = try Self.read(bytes)
        #expect(archive.serverVersion == "7.0.14" && archive.formatVersion == "0.1")
        #expect(archive.collections.map(\.name) == ["users", "empty", "orders"] && archive.collections.allSatisfy { $0.database == "shop" && $0.type == "collection" })
        #expect(archive.collections[0].metadata == Bytes.metadata("users"))
        #expect(documents == [0: users.flatMap(\.self), 2: orders.flatMap(\.self)] && ends == [0, 1, 2])
        #expect(archive.offset == Int64(bytes.count))
    }

    /// `mongodump` copies several collections at once.
    @Test func interleavedBlocks() throws {
        let users = (0..<6).map { Self.note($0, "u") }, orders = (0..<4).map { Self.note($0, "o") }
        let bytes = Bytes.prelude(Bytes.collection("users"), Bytes.collection("orders"))
            + Bytes.block("orders", Array(orders[..<1])) + Bytes.block("users", Array(users[..<3])) + Bytes.block("orders", Array(orders[1...]))
            + Bytes.finish("orders", orders) + Bytes.block("users", []) + Bytes.block("users", Array(users[3...])) + Bytes.finish("users", users)
        let (_, documents, ends) = try Self.read(bytes)
        #expect(documents == [0: users.flatMap(\.self), 1: orders.flatMap(\.self)] && ends == [1, 0])
    }

    /// Before MongoDB 8.3, the documents of a time series are in another collection.
    @Test(arguments: ["system.buckets.weather", "weather"]) func timeSeries(_ name: String) throws {
        let buckets = [Self.note(1, "bucket")]
        let bytes = Bytes.prelude(Bytes.collection("weather", type: "timeseries")) + Bytes.block(name, buckets) + Bytes.finish(name, buckets)
        let (_, documents, ends) = try Self.read(bytes)
        #expect(documents == [0: buckets[0]] && ends == [0])
    }

    /// For Swift both names are the same text.
    @Test func namesAreBytes() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}", one = [Self.note(1)], two = [Self.note(2)]
        let bytes = Bytes.prelude(Bytes.collection(composed), Bytes.collection(decomposed))
            + Bytes.block(decomposed, two) + Bytes.finish(decomposed, two) + Bytes.block(composed, one) + Bytes.finish(composed, one)
        #expect(try Self.read(bytes).documents == [0: one[0], 1: two[0]])
    }

    /// The bytes are not what a decoder accepts: they still arrive as they are.
    @Test func documentsAreNotDecoded() throws {
        let strange = [Bytes.document([0x42, 0x61, 0, 1, 2, 3]), Bytes.document([0x02, 0x61, 0, 0xFF, 0xFF, 0xFF, 0x7F])]
        let bytes = Bytes.prelude(Bytes.collection("a")) + Bytes.block("a", strange) + Bytes.finish("a", strange)
        #expect(try Self.read(bytes).documents == [0: strange.flatMap(\.self)])
    }

    @Test func largeCollectionsComeInBatches() throws {
        let large = (0..<5).map { Self.note($0, String(repeating: "x", count: 1_500_000)) }, small = (0..<25_000).map { Self.note($0) }
        var checksum = CRC64()
        checksum.update(large.flatMap(\.self))
        let bytes = Bytes.prelude(Bytes.collection("large"), Bytes.collection("small"))
            + Bytes.block("large", large) + Bytes.finish("large", checksum: checksum.value) + Bytes.block("small", small) + Bytes.finish("small", small)
        let file = try ScratchFile(bytes)
        defer { withExtendedLifetime(file) {} }
        var archive = try ArchiveReader(try file.reader)
        var counts: [Int: [Int]] = [:]
        while let event = try archive.next() {
            guard case .documents(let position, let batch) = event else { continue }
            #expect(batch.bytes.count <= 4 << 20)
            counts[position, default: []].append(batch.count)
        }
        #expect(counts == [0: [2, 2, 1], 1: [10_000, 10_000, 5000]])
    }

    // MARK: Files that are not right

    static let damaged: [(String, [UInt8], String)] = {
        let note = [Self.note(1, "one")], list = Bytes.prelude(Bytes.collection("a"), Bytes.collection("b"))
        let a = Bytes.block("a", note) + Bytes.finish("a", note), b = Bytes.finish("b")
        func badSize(_ size: Int32) -> [UInt8] { list + Bytes.block("a", []).dropLast(4) + Bytes.little(size) + Array(repeating: 0, count: 64) }
        var unterminated = note[0]
        unterminated[unterminated.count - 1] = 1
        return [
            ("nothing", [], "not an archive"), ("text", Array("CREATE TABLE a (b int);".utf8), "not an archive"), ("other magic", [0x6D, 0xE2, 0x99], "not an archive"),
            ("gzip", [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3, 1, 2], "gunzip"),
            ("only the magic", Bytes.magic, "cut"), ("no header", Bytes.magic + Bytes.end, "no header"), ("no collections end", Bytes.magic + Bytes.header(), "cut"),
            ("no documents of b", list + a, "“b”"), ("no end of a", list + b + Bytes.block("a", note), "“a”"),
            ("wrong checksum", list + b + Bytes.block("a", note) + Bytes.finish("a", note, checksum: 5), "checksum"),
            ("changed document", list + b + Bytes.block("a", [Self.note(1, "onf")]) + Bytes.finish("a", note), "checksum"),
            ("missing document", list + b + Bytes.block("a", []) + Bytes.finish("a", note), "checksum"),
            ("more after the end", list + a + b + Bytes.block("a", note), "after its end"), ("twice the end", list + a + b + Bytes.finish("a", note), "after its end"),
            ("documents in the last block", list + b + Bytes.finish("a").dropLast(4) + note[0] + Bytes.end, "after its end"),
            ("unknown collection", list + Bytes.block("c", note), "not in its list"), ("other database", list + Bytes.block("a", in: "x", note), "not in its list"),
            ("block without header", list + a + Bytes.end, "without a header"), ("block without names", list + Bytes.document() + Bytes.end, "does not say its collection"),
            ("no checksum", list + Bytes.document(Bytes.string("db", "shop"), Bytes.string("collection", "b"), Bytes.bool("EOF", true)) + Bytes.end, "checksum"),
            ("negative size", badSize(-2), "impossible size"), ("tiny size", badSize(4), "impossible size"), ("huge size", badSize(.max), "impossible size"),
            ("more than 16 MB", badSize((16 << 20) + (16 << 10) + 1), "impossible size"), ("longer than the file", badSize(16 << 20), "cut"),
            ("document without its end", list + Bytes.block("a", [unterminated]), "without its end"),
            ("collection twice", Bytes.prelude(Bytes.collection("a"), Bytes.collection("a")), "twice"),
            ("collection without a name", Bytes.prelude(Bytes.document(Bytes.string("db", "shop"))), "no name"),
            ("empty name", Bytes.prelude(Bytes.collection("")), "not valid"), ("name with a zero", Bytes.prelude(Bytes.collection("a\0b")), "not valid"),
            ("endless name", Bytes.prelude(Bytes.collection(String(repeating: "x", count: 256))), "not valid"),
            ("text that is not UTF-8", Bytes.magic + Bytes.document([0x02, 0x61, 0, 2, 0, 0, 0, 0xFF, 0]) + Bytes.end, "cannot be read"),
            ("nested to the end", Bytes.magic + Self.nested(5000) + Bytes.end, "cannot be read"),
        ]
    }()

    private static func nested(_ depth: Int) -> [UInt8] { (0..<depth).reduce(Bytes.document()) { inner, _ in Bytes.document([0x03, 0x61, 0] + inner) } }

    @Test func damagedFiles() async {
        for (name, bytes, text) in Self.damaged {
            let error = await failure { try Self.read(bytes) }
            #expect(error?.message.contains(text) == true, "\(name): \(error?.message ?? "")")
            #expect(error?.kind == (name == "gzip" ? .unsupported : .file), "\(name)")
        }
    }

    private static let sample: [UInt8] = {
        let users = [Self.note(1, "ana"), Self.note(2)], orders = [Self.note(3, "x")]
        return Bytes.prelude(Bytes.collection("users"), Bytes.collection("orders"))
            + Bytes.block("users", Array(users[..<1])) + Bytes.block("orders", orders) + Bytes.block("users", Array(users[1...]))
            + Bytes.finish("users", users) + Bytes.finish("orders", orders)
    }()

    @Test func cutAnywhere() throws {
        _ = try Self.read(Self.sample)
        for length in 0..<Self.sample.count {
            #expect(throws: DBError.self, "\(length)") { try Self.read(Array(Self.sample[..<length])) }
        }
    }

    /// Whatever one byte says, the documents are the ones that were saved or there is an error.
    @Test func anyByteChanged() throws {
        let good = try Self.read(Self.sample).documents
        var random = SystemRandomNumberGenerator()
        for position in Self.sample.indices {
            var bytes = Self.sample
            bytes[position] ^= 1 << UInt8.random(in: 0..<8, using: &random)
            do {
                #expect(try Self.read(bytes).documents == good, "\(position)")
            } catch {
                #expect(error is DBError, "\(position)")
            }
        }
    }
}

/// The writer, compared with bytes written from the description of the format.
struct ArchiveWriterTests {
    @Test func bytes() throws {
        let file = try ScratchFile(), output = DumpWriter(file.descriptor)
        let one = Bytes.document(Bytes.int32("_id", 1)), two = Bytes.document(Bytes.int32("_id", 2))
        var writer = try ArchiveWriter(output, serverVersion: "8.0.4")
        try writer.list(ArchivedCollection(database: "shop", name: "users", type: "collection", metadata: "{}"))
        try writer.list(ArchivedCollection(database: "shop", name: "v", type: "view", metadata: ""))
        try writer.endList()
        try writer.begin("users", in: "shop")
        for document in [one, two] {
            var documents = RawDocuments()
            documents.append(document[...])
            try writer.write(documents)
        }
        try writer.end()
        try writer.begin("v", in: "shop")
        try writer.end()
        try writer.flush()

        let header = Bytes.document(Bytes.int32("concurrent_collections", 1), Bytes.string("version", "0.1"), Bytes.string("server_version", "8.0.4"),
                                    Bytes.string("tool_version", "\(AppIdentity.appName) \(AppIdentity.version)"))
        let expected = Bytes.prelude(Bytes.collection("users", metadata: "{}"), Bytes.collection("v", type: "view", metadata: ""), header: header)
            + Bytes.block("users", [one, two]) + Bytes.finish("users", [one, two]) + Bytes.block("v", []) + Bytes.finish("v")
        #expect(try file.content == expected)
        #expect(writer.bytes == Int64(expected.count) && writer.documentCount == 2)
    }

    /// Even when part of it is in the file already, and when the archive does not start at the beginning of the file.
    @Test func beginsASectionAgain() throws {
        let file = try ScratchFile(), output = DumpWriter(file.descriptor)
        try file.descriptor.writeAll(Array("before".utf8))
        var writer = try ArchiveWriter(output, serverVersion: "8.0.4")
        try writer.list(ArchivedCollection(database: "shop", name: "a", type: "collection", metadata: ""))
        try writer.endList()
        try writer.begin("a", in: "shop")
        var wrong = RawDocuments(), right = RawDocuments()
        for number in 0..<10 { wrong.append(Bytes.document(Bytes.int32("_id", Int32(number)), Bytes.string("x", String(repeating: "x", count: 100_000)))[...]) }
        right.append(Bytes.document(Bytes.int32("_id", 5))[...])
        try writer.write(wrong)
        #expect(writer.sectionCount == 10)
        try writer.restart()
        #expect(writer.sectionCount == 0)
        try writer.write(right)
        try writer.end()
        try writer.flush()

        let content = try file.content
        #expect(content.starts(with: "before".utf8))
        #expect(content.count == 6 + Int(writer.bytes) && writer.documentCount == 1)
        #expect(Array(content.suffix(right.bytes.count + 4 + Bytes.finish("a", [right.bytes]).count)) == right.bytes + Bytes.end + Bytes.finish("a", [right.bytes]))
    }

    /// `mongorestore` only accepts the canonical style.
    @Test func metadata() throws {
        let definition = CollectionDefinition(options: ["capped": true, "size": .int64(4096)], indexes: [["v": 2, "key": ["_id": 1], "name": "_id_"]])
        #expect(definition.metadata(name: "a", type: "collection", identifier: "00ff")
            == #"{"options":{"capped":true,"size":{"$numberLong":"4096"}},"indexes":[{"v":{"$numberInt":"2"},"key":{"_id":{"$numberInt":"1"}},"name":"_id_"}],"#
            + #""uuid":"00ff","collectionName":"a","type":"collection"}"#)
        #expect(CollectionDefinition(options: [:], indexes: []).metadata(name: "a", type: "view", identifier: nil)
            == #"{"indexes":[],"collectionName":"a","type":"view"}"#)
    }
}
