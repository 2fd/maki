import DBCore
import Foundation
import Testing
@testable import DBMongo

private typealias Bytes = ArchiveBytes

/// What an archive says about itself, without a server (DMP-7).
struct MongoArchiveTests {
    private func inspect(_ bytes: [UInt8]) throws -> DumpInspection {
        let file = try ScratchFile(bytes)
        defer { withExtendedLifetime(file) {} }
        return try MongoArchive.inspect(try file.reader)
    }

    @Test func recognizes() {
        #expect(MongoArchive.signatureLength == 4)
        #expect(MongoArchive.recognizes(Data(Bytes.magic + [1, 2])))
        for other in [[], Array(Bytes.magic.dropLast()), Array("PGDMP".utf8), [0x1F, 0x8B, 8, 0]] as [[UInt8]] { #expect(!MongoArchive.recognizes(Data(other))) }
    }

    /// The documents do not matter yet, not even if they are all there.
    @Test func onlyReadsTheStart() throws {
        let view = Bytes.collection("active", type: "view", metadata: Bytes.metadata("active", type: "view", options: #"{"viewOn":"users","pipeline":[]}"#))
        #expect(try inspect(Bytes.prelude(Bytes.collection("users"), view))
            == DumpInspection(format: .mongoArchive, engine: .mongodb, source: "MongoDB 7.0.14", database: "shop", objects: ["users", "active"]))
    }

    @Test func severalDatabases() async throws {
        let bytes = Bytes.prelude(Bytes.collection("a", in: "two"), Bytes.collection("a", in: "one"), Bytes.collection("system.version", in: "admin"))
        let error = await failure { try inspect(bytes) }
        #expect(error?.kind == .unsupported)
        #expect(error?.message.hasPrefix("The archive has 2 databases, and only one can be restored at a time: “one” and “two”.") == true)
        let settings = Bytes.prelude(Bytes.collection("a", in: "admin"), Bytes.collection("a", in: "config"))
        #expect(await failure { try inspect(settings) }?.kind == .unsupported)
    }

    /// A copy of a whole server with one database of an application, as `mongodump --oplog` makes it.
    @Test func whatIsNotRestored() throws {
        let bytes = Bytes.prelude(Bytes.collection("system.users", in: "admin"), Bytes.collection("system.version", in: "admin"), Bytes.collection("settings", in: "config"),
                                  Bytes.collection("oplog", in: "", metadata: ""), Bytes.collection("users"), Bytes.collection("system.js"),
                                  Bytes.collection("$admin.system.users"), Bytes.collection("system.profile"))
        let inspection = try inspect(bytes)
        #expect(inspection.database == "shop" && inspection.objects == ["users", "system.js"])
        #expect(inspection.warnings == [
            "Users, roles and settings of the server are not restored: the databases “admin” and “config” of the archive.",
            "The users and roles of the archive are not restored.",
            "The archive has the changes that were made during the copy (oplog), and they are not applied: the collections may not be of the same instant.",
            "Collections that belong to the server are not restored: “system.profile”.",
            "It brings JavaScript code that the server can run: “system.js”.",
        ])
    }

    @Test func code() throws {
        let options = #"{"viewOn":"a","pipeline":[{"$addFields":{"x":{"\u0024function":{"body":"f","args":[],"lang":"js"}}}},{"$match":{"y":"$where"}}]}"#
        let harmless = #"{"viewOn":"a","pipeline":[{"$match":{"y":"$function"}}]}"#
        let bytes = Bytes.prelude(Bytes.collection("v", type: "view", metadata: Bytes.metadata("v", type: "view", options: options)),
                                  Bytes.collection("w", type: "view", metadata: Bytes.metadata("w", type: "view", options: harmless)))
        #expect(try inspect(bytes).warnings == ["It brings JavaScript code that the server can run: “v”."])
    }

    @Test func otherVersions() throws {
        let header = Bytes.header(server: "8.0\u{202E}\n<b>", version: "0.2")
        let inspection = try inspect(Bytes.prelude(Bytes.collection("a"), header: header))
        #expect(inspection.source == "MongoDB 8.0b")
        #expect(inspection.warnings == ["The archive has another version of the format (“0.2”) than the one that this app knows, 0.1."])
        #expect(try inspect(Bytes.prelude(Bytes.collection("a"), header: Bytes.header(server: ""))).source == nil)
    }

    @Test func definitionsThatCannotBeRead() async throws {
        let deep = String(repeating: "[", count: 5000), long = #"{"options":{"a":""# + String(repeating: "x", count: 5 << 20) + #""}}"#
        for (type, metadata) in [("collection", "{"), ("collection", "[]"), ("collection", #"{"options":5}"#), ("collection", #"{"indexes":{}}"#), ("collection", #"{"indexes":[1]}"#),
                                 ("collection", #"{"options":\#(deep)}"#), ("collection", long), ("view", ""), ("timeseries", ""), ("timeseries", #"{"options":{}}"#)] {
            let error = await failure { try inspect(Bytes.prelude(Bytes.collection("a", type: type, metadata: metadata))) }
            #expect(error?.kind == .file && error?.message.contains("“a”") == true, "\(type) \(metadata.prefix(30))")
        }
        // Old archives write less.
        for metadata in ["", "{}", #"{"options":null,"indexes":null}"#, #"{"options":{"create":"a"},"indexes":[{"v":1,"key":{"_id":1},"name":"_id_","ns":"shop.a"}]}"#] {
            #expect(try inspect(Bytes.prelude(Bytes.collection("a", type: "", metadata: metadata))).objects == ["a"])
        }
    }

    @Test func tooManyCollections() async throws {
        var list: [UInt8] = []
        for number in 0...100_000 { list += Bytes.collection("c\(number)", metadata: "") }
        let bytes = Bytes.magic + Bytes.header() + list + Bytes.end
        #expect(await failure { try inspect(bytes) }?.kind == .unsupported)
    }
}
