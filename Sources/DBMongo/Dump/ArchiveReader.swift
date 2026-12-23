import DBCore
import DBLanguage
import Foundation

/// Reads an archive from start to end, with the blocks of its collections in any order. See `ArchiveFormat`.
///
/// Nothing in the file is trusted: memory follows what was read, never what a length says, and has a limit.
struct ArchiveReader {
    enum Event: Sendable {
        /// Some documents of a collection, which is a position in `collections`.
        case documents(Int, RawDocuments)
        /// The collection is complete and its checksum is right.
        case end(Int)
    }

    private enum State {
        case unseen, open(CRC64), complete
    }

    /// A server with this many has other problems.
    private static let maximumCollections = 100_000
    private static let maximumListSize: Int64 = 128 << 20
    /// What `documents` hands over at once: enough for a fast network, and a short wait to stop or to show progress. The server accepts
    /// 48 MB and 100,000 documents.
    private static let batchSize = 4 << 20
    private static let batchCount = 10_000

    let serverVersion: String
    let formatVersion: String
    let omissions: Omissions
    let collections: [ArchivedCollection]

    private var blocks: BlockReader
    private var states: [State]
    /// Position of each collection by the name that its blocks have.
    private var positions: [ExactName: Int] = [:]
    private var current: Int?

    static func recognizes(_ start: [UInt8]) -> Bool { start.starts(with: ArchiveFormat.magic) }

    /// Reads the prelude.
    init(_ input: DumpReader) throws {
        input.seek(to: 0)
        var blocks = BlockReader(input)
        let start = try blocks.start(ArchiveFormat.magic.count)
        // RFC 1952.
        guard !start.starts(with: [0x1F, 0x8B]) else {
            throw DBError.unsupported("The file is compressed with gzip, as “mongodump --gzip” does. Decompress it first, for example with “gunzip”.")
        }
        guard Self.recognizes(start) else { throw DBError.file("The file is not an archive of mongodump.") }

        guard let header = try blocks.document() else { throw ArchiveFormat.damaged("it has no header") }
        serverVersion = header["server_version"]?.stringValue ?? ""
        formatVersion = header["version"]?.stringValue ?? ""
        omissions = Omissions(header: header)
        var collections: [ArchivedCollection] = []
        while let document = try blocks.document() {
            let collection = try ArchivedCollection(document)
            guard collections.count < Self.maximumCollections, blocks.offset < Self.maximumListSize else {
                throw DBError.unsupported("The archive has too many collections: up to \(Self.maximumCollections) can be read.")
            }
            guard positions.updateValue(collections.count, forKey: Self.key(collection.database, collection.name)) == nil else {
                throw ArchiveFormat.damaged("it has “\(collection.name)” twice in its list")
            }
            collections.append(collection)
        }
        for (position, collection) in collections.enumerated() where collection.type == ArchivedCollection.timeSeries {
            let key = Self.key(collection.database, ArchiveFormat.bucketPrefix + collection.name)
            if positions[key] == nil { positions[key] = position }
        }
        self.collections = collections
        states = Array(repeating: .unseen, count: collections.count)
        self.blocks = blocks
    }

    /// How much of the file was used.
    var offset: Int64 { blocks.offset }

    /// `nil` at the end of a complete archive.
    mutating func next() throws -> Event? {
        while true {
            if let current {
                if let batch = try documents(of: current) { return .documents(current, batch) }
                self.current = nil
            }
            guard try !blocks.isAtEnd() else {
                guard let missing = states.firstIndex(where: { if case .complete = $0 { false } else { true } }) else { return nil }
                throw DBError.file("The archive is cut: it does not have all the documents of “\(collections[missing].name)”.")
            }
            if let finished = try header() { return .end(finished) }
        }
    }

    // MARK: Blocks

    /// Reads the header of a block, and the whole block when it is the last of its collection.
    /// - Returns: The collection that is complete now.
    private mutating func header() throws -> Int? {
        guard let header = try blocks.document() else { throw ArchiveFormat.damaged("it has a block without a header") }
        guard let database = header["db"]?.stringValue, let name = header["collection"]?.stringValue else {
            throw ArchiveFormat.damaged("a block does not say its collection")
        }
        guard let position = positions[Self.key(database, name)] else { throw ArchiveFormat.damaged("it has documents of a collection that is not in its list") }
        let checksum: CRC64
        switch states[position] {
        case .unseen: checksum = CRC64()
        case .open(let value): checksum = value
        case .complete: throw ArchiveFormat.damaged("it has more documents of “\(name)” after its end")
        }
        guard header["EOF"] == .bool(true) else {
            states[position] = .open(checksum)
            current = position
            return nil
        }
        guard case .int64(let expected) = header["CRC"], UInt64(bitPattern: expected) == checksum.value else {
            throw ArchiveFormat.damaged("the documents of “\(name)” are not the ones that were saved, because their checksum is another")
        }
        guard try blocks.nextSize() == nil else { throw ArchiveFormat.damaged("it has more documents of “\(name)” after its end") }
        states[position] = .complete
        return position
    }

    /// `nil` at the end of the block.
    private mutating func documents(of position: Int) throws -> RawDocuments? {
        var batch = RawDocuments()
        while batch.count < Self.batchCount, try blocks.append(to: &batch, limit: Self.batchSize) {}
        guard batch.count > 0 else { return nil }
        if case .open(var checksum) = states[position] {
            checksum.update(batch.bytes)
            states[position] = .open(checksum)
        }
        return batch
    }

    /// Neither name can have a zero.
    private static func key(_ database: String, _ name: String) -> ExactName { ExactName("\(database)\0\(name)") }
}

/// Documents and end marks, one by one.
private struct BlockReader {
    private static let chunkSize = 1 << 20
    /// `ArchiveFormat.end`, where the length of a document would be.
    private static let endMark = -1

    private let input: DumpReader
    private var buffer: [UInt8] = []
    private var position = 0
    /// Of the next document, once it was read.
    private var size: Int?

    init(_ input: DumpReader) { self.input = input }

    var offset: Int64 { input.offset - Int64(buffer.count - position) }

    mutating func isAtEnd() throws -> Bool { try !fill(1) }

    /// The first bytes of the file, as many as there are up to `count`.
    mutating func start(_ count: Int) throws -> [UInt8] {
        _ = try fill(count)
        let start = Array(buffer.prefix(count))
        position = start.count
        return start
    }

    /// How long the next document is, without reading it. For an end mark it is `nil`, and what comes after it is next.
    mutating func nextSize() throws -> Int? {
        if let size { return size }
        guard try fill(4) else { throw Self.cut }
        let size = RawDocuments.length(buffer[position...])
        guard size != Self.endMark else {
            position += 4
            return nil
        }
        guard size >= RawDocuments.minimumSize, size <= ArchiveFormat.maximumDocumentSize else {
            throw ArchiveFormat.damaged("it has a document of an impossible size at byte \(offset)")
        }
        self.size = size
        return size
    }

    /// Adds the next document, if it has room. An end mark stays for the next call.
    mutating func append(to batch: inout RawDocuments, limit: Int) throws -> Bool {
        if batch.count > 0, try fill(4), RawDocuments.length(buffer[position...]) == Self.endMark { return false }
        guard let size = try nextSize(), batch.count == 0 || batch.bytes.count + size <= limit else { return false }
        batch.append(try take(size))
        return true
    }

    /// `nil` for an end mark.
    mutating func document() throws -> MongoDocument? {
        guard let size = try nextSize() else { return nil }
        let start = offset
        do {
            return try BSONDecoder.document(try take(size))
        } catch DBError.protocolViolation {
            throw ArchiveFormat.damaged("it has a header that cannot be read at byte \(start)")
        }
    }

    private mutating func take(_ size: Int) throws -> ArraySlice<UInt8> {
        guard try fill(size) else { throw Self.cut }
        guard buffer[position + size - 1] == 0 else { throw ArchiveFormat.damaged("it has a document without its end at byte \(offset)") }
        defer { position += size }
        self.size = nil
        return buffer[position..<position + size]
    }

    /// Reads until there are `count` bytes from `position` on.
    /// - Returns: False when the file ends before.
    private mutating func fill(_ count: Int) throws -> Bool {
        while buffer.count - position < count {
            if position > 0 {
                buffer.removeFirst(position)
                position = 0
            }
            let chunk = try input.read(upTo: Self.chunkSize)
            guard !chunk.isEmpty else { return false }
            buffer.append(contentsOf: chunk)
        }
        return true
    }

    private static let cut = DBError.file("The archive is cut: it ends before it should.")
}
