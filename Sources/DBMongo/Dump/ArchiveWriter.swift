import DBCore
import DBLanguage
import Foundation
import System

/// Writes an archive with one collection after the other. See `ArchiveFormat`.
struct ArchiveWriter {
    private struct Section {
        let database: String
        let name: String
        let start: Int64
        var checksum = CRC64()
        var count = 0
    }

    private let output: DumpWriter
    private var section: Section?
    private(set) var bytes: Int64 = 0
    /// Documents of the collections that are complete.
    private(set) var documentCount = 0

    /// Writes the start. The list of collections comes next.
    init(_ output: DumpWriter, serverVersion: String, omissions: Omissions = Omissions()) throws {
        self.output = output
        try write(ArchiveFormat.magic)
        var header: MongoDocument = [
            "concurrent_collections": 1, "version": .string(ArchiveFormat.version), "server_version": .string(serverVersion),
            "tool_version": .string("\(AppIdentity.appName) \(AppIdentity.version)"),
        ]
        omissions.complete(&header)
        try write(header)
    }

    /// Adds a collection to the list. `endList` closes it.
    mutating func list(_ collection: ArchivedCollection) throws { try write(collection.document) }
    mutating func endList() throws { try write(ArchiveFormat.end) }

    // MARK: Documents

    /// Documents of the open section.
    var sectionCount: Int { section?.count ?? 0 }

    mutating func begin(_ name: String, in database: String) throws {
        section = Section(database: database, name: name, start: bytes)
        try write(Self.header(database, name, checksum: nil))
    }

    mutating func write(_ documents: RawDocuments) throws {
        section?.checksum.update(documents.bytes)
        section?.count += documents.count
        try write(documents.bytes)
    }

    mutating func end() throws {
        guard let section else { return }
        try write(ArchiveFormat.end)
        try write(Self.header(section.database, section.name, checksum: section.checksum.value))
        try write(ArchiveFormat.end)
        documentCount += section.count
        self.section = nil
    }

    /// Takes back what the open section has, to begin it again.
    mutating func restart() throws {
        guard let section else { return }
        try output.discard(last: bytes - section.start)
        bytes = section.start
        try begin(section.name, in: section.database)
    }

    func flush() throws { try output.flush() }

    // MARK: Bytes

    private static func header(_ database: String, _ name: String, checksum: UInt64?) -> MongoDocument {
        ["db": .string(database), "collection": .string(name), "EOF": .bool(checksum != nil), "CRC": .int64(Int64(bitPattern: checksum ?? 0))]
    }

    private mutating func write(_ document: MongoDocument) throws { try write(try BSONEncoder.encode(document)) }

    private mutating func write(_ content: [UInt8]) throws {
        try output.write(Data(content))
        bytes += Int64(content.count)
    }
}

private extension DumpWriter {
    /// Cuts the end of the file. `bytes` still counts what was cut.
    func discard(last count: Int64) throws {
        try flush()
        do {
            let end = try file.seek(offset: -count, from: .current)
            try file.resize(to: end)
        } catch let error as Errno {
            throw DBError.file("The file could not be written again from the middle: \(error.localizedDescription).")
        }
    }
}
