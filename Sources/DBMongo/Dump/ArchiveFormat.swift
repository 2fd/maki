import DBCore
import DBLanguage

/// What `mongodump --archive` writes and `mongorestore --archive` reads, as `common/archive` of the MongoDB Database Tools defines it
/// (Apache 2.0, https://github.com/mongodb/mongo-tools/tree/master/common/archive):
///
///     archive    = magic prelude block*
///     magic      = 6D E2 99 81
///     prelude    = header collection* end
///     header     = {concurrent_collections: int32, version: "0.1", server_version: string, tool_version: string}
///     collection = {db: string, collection: string, metadata: string, size: int32, type: string}
///     block      = {db: string, collection: string, EOF: false, CRC: int64 0} document* end
///                | {db: string, collection: string, EOF: true, CRC: int64} end
///     end        = FF FF FF FF
///
/// Everything between braces is a BSON document. `metadata` is canonical Extended JSON with the options and the indexes, or empty.
/// The documents of a collection may be in several blocks, with blocks of other collections in between. The one with `EOF` is its last,
/// and has the CRC-64 of all its documents. Every collection of the prelude has it, and views too, although they have no documents.
///
/// This app adds two fields that the tools ignore: `left_out` in the header (see `Omissions`), and `unknown` in the metadata (see
/// `CollectionDefinition`).
///
/// The documents of a time series are its buckets, as the server stores them. Before MongoDB 8.3 they are in another collection, with
/// this prefix in its name, and their blocks have that name.
enum ArchiveFormat {
    static let magic: [UInt8] = [0x6D, 0xE2, 0x99, 0x81]
    static let end: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]
    static let version = "0.1"
    static let bucketPrefix = "system.buckets."
    /// Servers store up to 16 MB, and add some fields of their own to what they copy.
    static let maximumDocumentSize = (16 << 20) + (16 << 10)

    static func damaged(_ what: String) -> DBError { .file("The archive is damaged: \(what).") }
}

/// A collection, view or time series in the prelude.
struct ArchivedCollection: Sendable, Hashable {
    static let timeSeries = "timeseries"
    static let view = "view"

    var database: String
    var name: String
    /// What `listCollections` says. Old archives have none.
    var type: String
    /// Empty when the archive has the documents only.
    var metadata: String

    var document: MongoDocument {
        ["db": .string(database), "collection": .string(name), "metadata": .string(metadata), "size": 0, "type": .string(type)]
    }

    init(database: String, name: String, type: String, metadata: String) {
        self.database = database
        self.name = name
        self.type = type
        self.metadata = metadata
    }

    init(_ document: MongoDocument) throws(DBError) {
        guard let database = document["db"]?.stringValue, let name = document["collection"]?.stringValue else {
            throw ArchiveFormat.damaged("a collection of its list has no name")
        }
        // https://www.mongodb.com/docs/manual/reference/limits/#naming-restrictions
        guard database.utf8.count <= 64, (1...255).contains(name.utf8.count), !database.utf8.contains(0), !name.utf8.contains(0) else {
            throw ArchiveFormat.damaged("a collection of its list has a name that is not valid")
        }
        self.init(database: database, name: name, type: document["type"]?.stringValue ?? "", metadata: document["metadata"]?.stringValue ?? "")
    }
}

/// A name as the server compares it, by its bytes. For Swift, an accented letter is equal to the same letter with a separate accent.
struct ExactName: Sendable, Hashable {
    let text: String
    init(_ text: String) { self.text = text }
    static func == (one: ExactName, other: ExactName) -> Bool { one.text.utf8.elementsEqual(other.text.utf8) }
    func hash(into hasher: inout Hasher) {
        for byte in text.utf8 { hasher.combine(byte) }
    }
}
