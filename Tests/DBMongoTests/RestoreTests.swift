import DBCore
import DBLanguage
import Foundation
import Synchronization
import Testing
@testable import DBMongo

private typealias Bytes = ArchiveBytes

@discardableResult
func restore(_ bytes: [UInt8], into session: MongoSession, _ options: RestoreOptions = RestoreOptions(),
             progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
    let file = try ScratchFile(bytes)
    return try await session.restore(try MongoArchive.inspect(try file.reader), from: try file.reader, options: options, progress: progress)
}

private func note(_ number: Int32, _ text: String = "") -> [UInt8] { Bytes.document(Bytes.int32("_id", number), Bytes.string("text", text)) }
private func notes(_ range: Range<Int32>) -> [MongoDocument] { range.map { ["_id": .int32($0), "text": ""] } }

/// An archive with these collections, one after the other, and with nothing special in their definitions.
private func archive(_ collections: [(name: String, documents: [[UInt8]])]) -> [UInt8] {
    Bytes.magic + Bytes.header() + collections.flatMap { Bytes.collection($0.name) } + Bytes.end
        + collections.flatMap { Bytes.block($0.name, $0.documents) + Bytes.finish($0.name, $0.documents) }
}

@Suite(.timeLimit(.minutes(1)))
struct RestoreTests {
    /// Everything that `mongodump` writes in one file: options, indexes, views of views, and blocks in any order.
    @Test func aWholeArchive() async throws {
        let users = (0..<6).map { note($0) }, orders = (0..<2).map { note($0) }
        let index = #"{"v":{"$numberInt":"1"},"key":{"text":{"$numberInt":"-1"}},"name":"text_-1","ns":"other.users","background":true}"#
        let bytes = Bytes.prelude(
            Bytes.collection("recent", in: "other", type: "view", metadata: Bytes.metadata("recent", type: "view", options: #"{"viewOn":"active","pipeline":[]}"#)),
            Bytes.collection("active", in: "other", type: "view",
                             metadata: Bytes.metadata("active", type: "view", options: #"{"viewOn":"users","pipeline":[{"$match":{"active":true}}]}"#)),
            Bytes.collection("users", in: "other", metadata: Bytes.metadata("users", options: #"{"capped":true,"size":{"$numberLong":"4096"},"autoIndexId":true}"#, indexes: [index])),
            Bytes.collection("orders", in: "other"), Bytes.collection("empty", in: "other"))
            + Bytes.block("orders", in: "other", [orders[0]]) + Bytes.block("users", in: "other", Array(users[..<4])) + Bytes.finish("recent", in: "other")
            + Bytes.block("orders", in: "other", [orders[1]]) + Bytes.finish("orders", in: "other", orders) + Bytes.finish("active", in: "other")
            + Bytes.block("users", in: "other", Array(users[4...])) + Bytes.finish("users", in: "other", users) + Bytes.block("empty", in: "other", []) + Bytes.finish("empty", in: "other")
        let database = FakeDatabase(), server = try await database.start(), seen = Mutex<[DumpProgress]>([])
        // The database is the one of the connection, whatever name the archive has.
        let report = try await restore(bytes, into: try await connect(server)) { progress in seen.withLock { $0.append(progress) } }
        #expect(report == DumpReport(objects: 5, items: 8, bytes: Int64(bytes.count)))
        #expect(await database.collections == ["users": notes(0..<6), "orders": notes(0..<2), "empty": [], "active": [], "recent": []])
        #expect(server.commands.allSatisfy { ["shop", "admin"].contains($0["$db"]) } && server.protocolErrors.isEmpty)

        #expect(await database.options["users"] == ["capped": true, "size": .int64(4096)])
        #expect(await database.indexes == ["users": [["key": ["text": -1], "name": "text_-1", "v": 2]]])
        #expect(await database.options["recent"] == ["viewOn": "active", "pipeline": []])
        let order = server.commands.map { $0.first?.key ?? "" }
        #expect(order.lastIndex(of: "insert") ?? 99 < order.firstIndex(of: "createIndexes") ?? 0)
        #expect(server.commands.filter { $0["create"] != nil }.suffix(2).map { $0["create"] } == ["active", "recent"])
        #expect(server.commands.filter { $0["insert"] != nil }.allSatisfy { $0["ordered"] == false })

        let progress = seen.withLock { $0 }
        #expect(progress.first?.current == "Checking the file" && progress.contains { $0.current == "users" } && progress.contains { $0.current == "Indexes of users" })
        #expect(progress.allSatisfy { $0.totalBytes == Int64(bytes.count) && $0.totalObjects == 5 })
        #expect(progress.last == DumpProgress(completedObjects: 5, totalObjects: 5, bytes: Int64(bytes.count), totalBytes: Int64(bytes.count)))
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.bytes <= $1.bytes && $0.completedObjects <= $1.completedObjects })
    }

    @Test func documentsTravelAsTheyAre() async throws {
        // A regular expression with its options out of order and a field twice.
        let strange = Bytes.document(Bytes.int32("_id", 1), [0x0B, 0x72, 0, 0x61, 0, 0x78, 0x69, 0], Bytes.int32("a", 1), Bytes.int32("a", 2))
        let database = FakeDatabase(), server = try await database.start()
        try await restore(archive([("odd", [strange, note(2)])]), into: try await connect(server, purpose: .agent(readOnly: false)))
        #expect(server.requests.compactMap { $0.sequences["documents"] } == [strange + note(2)])
    }

    @Test func batches() async throws {
        let large = (0..<3).map { note($0, String(repeating: "x", count: 3_000_000)) }, small = (0..<12_000).map { note($0) }
        let database = FakeDatabase(), server = try await database.start()
        await database.override("insert", .reply(["ok": 1, "n": 1]))
        try await restore(archive([("large", large)]), into: try await connect(server))
        #expect(server.requests.compactMap { $0.sequences["documents"]?.count } == large.map(\.count))
        await database.override("insert", .reply(["ok": 1, "n": 100_000]))
        let report = try await restore(archive([("small", small)]), into: try await connect(server))
        #expect(server.commands.suffix(2).map { $0["documents"]?.arrayValue?.count } == [10_000, 2000])
        // The server cannot insert more than what it got.
        #expect(report.items == 12_000)
    }

    /// The largest document that a server stores is larger than any batch.
    @Test func aDocumentOf16MB() async throws {
        let size = 16 << 20, empty = note(1).count, document = note(1, String(repeating: "x", count: size - empty))
        #expect(document.count == size)
        var checksum = CRC64()
        checksum.update(document)
        let bytes = Bytes.prelude(Bytes.collection("a")) + Bytes.block("a", [document]) + Bytes.finish("a", checksum: checksum.value)
        let database = FakeDatabase()
        #expect(try await restore(bytes, into: try await connect(try await database.start())).items == 1)
        #expect(await database.collections["a"]?.count == 1)
    }

    // MARK: What was there before

    @Test func duplicatesAreCounted() async throws {
        let database = FakeDatabase(collections: ["users": [["_id": 1, "old": true], ["_id": 9]]])
        let server = try await database.start()
        let report = try await restore(archive([("users", (0..<4).map { note($0) }), ("orders", [note(1)])]), into: try await connect(server))
        #expect(report.items == 4 && report.objects == 2)
        #expect(report.warnings == [
            "“users” already existed: the documents were added to the ones that were there, and the options did not change.",
            "1 document of “users” not inserted: the collection already had others with the same _id, or with the same value in a unique index.",
        ])
        #expect(await database.collections["users"] == [["_id": 1, "old": true], ["_id": 9]] + [0, 2, 3].map { ["_id": .int32($0), "text": ""] })
        #expect(!server.commands.contains { $0["drop"] != nil || $0["create"] == "users" })
    }

    @Test func replacing() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<5), "other": documents(0..<2), "system.js": [["_id": "f"]]])
        await database.set(options: ["validator": ["name": ["$exists": true]]], of: "users")
        await database.set(indexes: [["v": 2, "key": ["name": 1], "name": "name_1"]], of: "users")
        await database.add(view: "v", on: "gone")
        let bytes = Bytes.prelude(Bytes.collection("users"), Bytes.collection("new"), Bytes.collection("system.js"),
                                  Bytes.collection("v", type: "view", metadata: Bytes.metadata("v", type: "view", options: #"{"viewOn":"users","pipeline":[]}"#)))
            + Bytes.block("users", [note(1)]) + Bytes.finish("users", [note(1)]) + Bytes.finish("new") + Bytes.finish("system.js") + Bytes.finish("v")
        let server = try await database.start()
        let report = try await restore(bytes, into: try await connect(server), RestoreOptions(replacesExisting: true))
        #expect(await database.collections == ["users": notes(1..<2), "new": [], "v": [], "other": documents(0..<2), "system.js": [["_id": "f"]]])
        #expect(await database.options["users"] == [:])
        #expect(await database.options["v"] == ["viewOn": "users", "pipeline": []])
        #expect(await database.indexes["users"] == nil)
        #expect(server.commands.compactMap { $0["drop"] } == ["users", "v"])
        #expect(report.warnings == ["It brings JavaScript code that the server can run: “system.js”.",
                                    "“system.js” already existed: the documents were added to the ones that were there, and the options did not change."])
    }

    private static let expiring = #"{"key":{"createdAt":{"$numberInt":"1"}},"name":"createdAt_1","expireAfterSeconds":{"$numberInt":"0"}}"#
    private static let expiration = "The archive makes the server delete old documents by itself, some time after the date that they have in a field: “users” (createdAt, after 0 seconds). "
        + "In a collection that already exists, a restore does not add these indexes unless it replaces it."
    private static let kept = "The index “createdAt_1” of “users” was not created: the server would delete the documents that the collection already had (createdAt, after 0 seconds)."

    /// The server would delete what the collection had before, and nobody can undo it.
    @Test(arguments: [nil, "0", "60", "unreadable"]) func anIndexThatDeletesTheDocumentsThatWereThere(present: String?) async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<5)])
        let old: MongoDocument? = present.flatMap(Int32.init).map { ["v": 2, "key": ["createdAt": 1], "name": "old", "expireAfterSeconds": .int32($0)] }
        if let old { await database.set(indexes: [old], of: "users") }
        let bytes = Bytes.prelude(Bytes.collection("users", metadata: Bytes.metadata("users", indexes: [Self.expiring, #"{"key":{"b":{"$numberInt":"1"}},"name":"b_1"}"#]))) + Bytes.finish("users")
        let file = try ScratchFile(bytes), server = try await database.start()
        #expect(try MongoArchive.inspect(try file.reader).warnings == [Self.expiration])
        if present == "unreadable" { await database.override("listIndexes", .reply(["ok": 0, "code": 13, "codeName": "Unauthorized", "errmsg": "not authorized"])) }
        let report = try await restore(bytes, into: try await connect(server))
        #expect(await database.indexes["users"] == [old, ["key": ["b": 1], "name": "b_1", "v": 2]].compactMap(\.self))
        #expect(!server.commands.contains { $0["createIndexes"] != nil && $0["indexes"]?.arrayValue?.contains { $0.documentValue?["expireAfterSeconds"] != nil } == true })
        // It has that one already.
        #expect(report.warnings == (present == "0" ? [] : [Self.kept]) + ["“users” already existed: the documents were added to the ones that were there, and the options did not change."])
    }

    /// What it replaces or creates is as the archive says, and the user saw it before.
    @Test(arguments: [true, false]) func anIndexThatDeletesDocumentsOfTheArchive(isThere: Bool) async throws {
        let database = FakeDatabase(collections: isThere ? ["users": documents(0..<5)] : [:])
        let bytes = Bytes.prelude(Bytes.collection("users", metadata: Bytes.metadata("users", indexes: [Self.expiring]))) + Bytes.finish("users")
        let report = try await restore(bytes, into: try await connect(try await database.start()), RestoreOptions(replacesExisting: isThere))
        #expect(await database.indexes["users"]?.first?["expireAfterSeconds"] == 0)
        #expect(report.warnings == [])
    }

    @Test func whatExpiresIsInTheInspection() throws {
        let series = #"{"timeseries":{"timeField":"t"},"expireAfterSeconds":{"$numberLong":"3600"}}"#, odd = #"{"key":{"a":{"$numberInt":"1"}},"name":"a_1","expireAfterSeconds":"x"}"#
        let bytes = Bytes.prelude(Bytes.collection("a", metadata: Bytes.metadata("a", indexes: [odd])), Bytes.collection("s", type: "timeseries", metadata: Bytes.metadata("s", type: "timeseries", options: series)))
            + Bytes.finish("a") + Bytes.finish("s")
        let file = try ScratchFile(bytes)
        #expect(try MongoArchive.inspect(try file.reader).warnings.first?.contains("in a field: “a” (a, after some time) and “s” (t, after 3600 seconds). ") == true)
    }

    /// A collection is only dropped when its turn comes.
    @Test func aFailureKeepsTheRest() async throws {
        let database = FakeDatabase(collections: ["a": documents(0..<1), "b": documents(0..<1), "c": documents(0..<1)])
        await database.override("insert", on: "b", .reply(["ok": 0, "code": 8000, "codeName": "AtlasError", "errmsg": "you are over your space quota"]))
        let session = try await connect(try await database.start())
        let bytes = archive([("a", [note(1), note(2)]), ("b", [note(1)]), ("c", [note(1)])])
        #expect(await failure { try await restore(bytes, into: session, RestoreOptions(replacesExisting: true)) } == .server(ServerError(
            message: "you are over your space quota. Nothing is undone: at least 2 documents inserted, and 1 of 3 collections complete. "
                + "It stopped at “b”, before the indexes and the views. What “b” had before was already dropped.", code: "AtlasError",
            hint: "The cluster is full: its tier has a limit of storage. Delete documents or indexes that nobody needs, or move it to a larger tier.")))
        #expect(await database.collections == ["a": notes(1..<3), "b": [], "c": documents(0..<1)])

        // Nobody knows whether this one was dropped, so the message cannot say that nothing changed.
        await database.override("drop", .hangUp)
        let error = await failure { try await restore(bytes, into: session, RestoreOptions(replacesExisting: true)) }
        #expect(error?.kind == .connection && error?.message.hasSuffix("What “a” had before was already dropped.") == true)
    }

    /// The archive says nothing about the collection: what the database says is kept.
    @Test func replacingWithDataOnly() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<5), "orders": documents(0..<1)])
        await database.set(options: ["capped": true, "size": 4096], of: "users")
        await database.set(indexes: [["v": 2, "key": ["text": 1], "name": "text_1"]], of: "users")
        let bytes = Bytes.prelude(Bytes.collection("users", metadata: ""), Bytes.collection("new", metadata: ""))
            + Bytes.block("users", [note(1)]) + Bytes.finish("users", [note(1)]) + Bytes.block("new", [note(2)]) + Bytes.finish("new", [note(2)])
        let session = try await connect(try await database.start())
        #expect(try await restore(bytes, into: session, RestoreOptions(replacesExisting: true)).warnings
            == ["The archive does not have all the options and indexes of “new”: what it does not say was not created."])
        #expect(await database.collections == ["users": notes(1..<2), "new": notes(2..<3), "orders": documents(0..<1)])
        #expect(await database.options["users"] == ["capped": true, "size": 4096])
        #expect(await database.indexes["users"] == [["key": ["text": 1], "name": "text_1", "v": 2]])

        // Without permission to read it, nothing is dropped.
        await database.set(hasDatabasePrivileges: false)
        let error = await failure { try await restore(bytes, into: session, RestoreOptions(replacesExisting: true)) }
        #expect(error?.kind == .unsupported && error?.message.hasSuffix("Nothing was changed.") == true)
        #expect(await database.collections["users"] == notes(1..<2))
    }

    // MARK: Documents that the server rejects

    /// The ones of a collection that existed. For the others, see `FidelityTests`.
    @Test func validationRules() async throws {
        let wrong = [Bytes.document(Bytes.int32("_id", 7)), Bytes.document(Bytes.int32("_id", 8))]
        let database = FakeDatabase(collections: ["a": []]), server = try await database.start()
        await database.set(options: ["validator": ["text": ["$exists": true]]], of: "a")
        let report = try await restore(archive([("a", [note(1)] + wrong + [note(2)])]), into: try await connect(server))
        #expect(report.items == 2)
        #expect(report.warnings.last == "2 documents of “a” not inserted: the validation rules of the collection reject them. Document failed validation")
        #expect(server.commands.allSatisfy { $0["bypassDocumentValidation"] == nil })
    }

    /// As `mongorestore`, any other error stops the restore.
    @Test func otherErrors() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        let wrong: MongoValue = ["index": 1, "code": 52, "errmsg": "The dollar ($) prefixed field is not valid"]
        await database.override("insert", .reply(["ok": 1, "n": 1, "writeErrors": [wrong]]))
        let bytes = archive([("a", [note(1), note(2)])])
        let error = await failure { try await restore(bytes, into: session) }
        #expect(error?.kind == .server && error?.message.contains("not valid. Nothing is undone: at least 1 document inserted, and 0 of 1 collection complete.") == true)

        await database.override("insert", .reply(["ok": 1, "n": 1, "writeErrors": [["index": 1, "code": 91, "errmsg": "shutting down"]]]))
        #expect(await failure { try await restore(bytes, into: session) }?.kind == .outcomeUnknown)

        await database.override("insert", .reply(["ok": 1, "n": 2, "writeConcernError": ["code": 64, "codeName": "WriteConcernFailed", "errmsg": "waiting for replication timed out"]]))
        let report = try await restore(bytes, into: session)
        #expect(report.items == 2 && report.warnings.last == "The replica set did not confirm all the documents, so a failover could undo some: "
            + "waiting for replication timed out (WriteConcernFailed).")
    }

    @Test func aLostConnection() async throws {
        let database = FakeDatabase()
        await database.override("insert", on: "b", .hangUp)
        let session = try await connect(try await database.start())
        let error = await failure { try await restore(archive([("a", [note(1)]), ("b", [note(1)])]), into: session) }
        #expect(error?.kind == .connection && error?.message.contains("at least 1 document inserted, and 1 of 2 collections complete. It stopped at “b”") == true)
    }

    @Test(.timeLimit(.minutes(1))) func cancelling() async throws {
        for command in ["insert", "createIndexes", "create"] {
            let database = FakeDatabase()
            await database.override(command, .ignore)
            let server = try await database.start(), session = try await connect(server)
            let index = #"{"v":{"$numberInt":"2"},"key":{"text":{"$numberInt":"1"}},"name":"text_1"}"#
            let bytes = Bytes.prelude(Bytes.collection("a", metadata: Bytes.metadata("a", indexes: [index]))) + Bytes.block("a", [note(1)]) + Bytes.finish("a", [note(1)])
            let task = Task { await failure { try await restore(bytes, into: session) } }
            try await eventually { server.commands.contains { $0.first?.key == command } }
            task.cancel()
            #expect(await task.value == .cancelled)
            // It asks the server to stop from another connection.
            #expect(server.commands.contains { $0["pipeline"] != nil })
        }
    }

    // MARK: Files that cannot be restored

    /// The file is checked to its end before the first change, even when only its last byte is wrong.
    @Test func aDamagedFileChangesNothing() async throws {
        let database = FakeDatabase(collections: ["a": documents(0..<1)])
        let server = try await database.start(), session = try await connect(server)
        let good = archive([("a", [note(1)]), ("b", [note(1)])])
        let last = Bytes.prelude(Bytes.collection("a"), Bytes.collection("b")) + Bytes.block("a", [note(1)]) + Bytes.finish("a", [note(1)])
            + Bytes.block("b", [note(1)]) + Bytes.finish("b", [note(1)], checksum: 1)
        let view = Bytes.prelude(Bytes.collection("v", type: "view", metadata: Bytes.metadata("v", type: "view", options: #"{"viewOn":"a","pipeline":[]}"#)))
            + Bytes.block("v", [note(1)]) + Bytes.finish("v", [note(1)])
        for (bytes, text) in [(Array(good.dropLast(1)), "cut"), (last, "checksum"), (view, "documents of its own")] {
            let error = await failure { try await restore(bytes, into: session, RestoreOptions(replacesExisting: true)) }
            #expect(error?.kind == .file && error?.message.contains(text) == true && error?.message.hasSuffix(" Nothing was changed.") == true, "\(error?.message ?? "")")
        }
        #expect(server.commands.isEmpty)
    }

    @Test func readOnlySessionsAndOtherFormats() async throws {
        let server = try await FakeDatabase().start(), file = try ScratchFile(archive([("a", [note(1)])]))
        let inspection = try MongoArchive.inspect(try file.reader)
        for purpose in [SessionPurpose.interactive(readOnly: true), .agent(readOnly: true)] {
            let session = try await connect(server, purpose: purpose)
            #expect(await failure { try await session.restore(inspection, from: try file.reader, options: RestoreOptions()) { _ in } }?.kind == .unsupported)
        }
        let session = try await connect(server)
        #expect(await failure { try await session.restore(DumpInspection(format: .sql), from: try file.reader, options: RestoreOptions()) { _ in } }?.kind == .unsupported)
        #expect(server.commands.isEmpty)
    }

    // MARK: Definitions

    /// Without this, an index of a collection with a collation would get that collation and mean something else.
    @Test func indexesWithoutTheCollationOfTheirCollection() async throws {
        let indexes = [#"{"key":{"a":{"$numberInt":"1"}},"name":"a_1"}"#, #"{"key":{"b":{"$numberInt":"1"}},"name":"b_1","collation":{"locale":"es"}}"#,
                       #"{"key":{"_id":{"$numberInt":"1"}},"name":"mine","unique":true,"clustered":true}"#, #"{"key":{"_id":"hashed"},"name":"_id_hashed"}"#]
        func bytes(_ options: String) -> [UInt8] {
            Bytes.prelude(Bytes.collection("a", metadata: Bytes.metadata("a", options: options, indexes: indexes))) + Bytes.finish("a")
        }
        let database = FakeDatabase(), session = try await connect(try await database.start())
        try await restore(bytes(#"{"collation":{"locale":"es"}}"#), into: session)
        #expect(await database.indexes["a"]?.map { $0["collation"] } == [["locale": "simple"], ["locale": "es"], ["locale": "simple"]])
        try await restore(bytes(#"{"collation":{"locale":"simple"}}"#), into: session, RestoreOptions(replacesExisting: true))
        #expect(await database.indexes["a"]?.map { $0["collation"] } == [nil, ["locale": "es"], nil])
        #expect(await database.indexes["a"]?.map { $0["name"] } == ["a_1", "b_1", "_id_hashed"])
    }

    @Test func aWrongIndexDoesNotStopTheOthers() async throws {
        let indexes = [#"{"key":{"text":{"$numberInt":"1"}},"name":"text_1","unique":true}"#, #"{"key":{"b":{"$numberInt":"1"}},"name":"b_1"}"#]
        let documents = [note(1), note(2)]
        let bytes = Bytes.prelude(Bytes.collection("a", metadata: Bytes.metadata("a", indexes: indexes))) + Bytes.block("a", documents) + Bytes.finish("a", documents)
        let database = FakeDatabase(), session = try await connect(try await database.start())
        let report = try await restore(bytes, into: session)
        #expect(report.warnings == ["The index “text_1” of “a” was not created: E11000 duplicate key in text_1 (DuplicateKey)."])
        #expect(await database.indexes["a"]?.map { $0["name"] } == ["b_1"])
        #expect(report.items == 2 && report.objects == 1)
    }

    @Test func viewsThatCannotBeCreated() async throws {
        func view(_ name: String, on source: String) -> [UInt8] {
            Bytes.collection(name, type: "view", metadata: Bytes.metadata(name, type: "view", options: #"{"viewOn":"\#(source)","pipeline":[]}"#))
        }
        // `x` and `y` read each other.
        let bytes = Bytes.prelude(view("v", on: "a"), view("x", on: "y"), view("y", on: "x"), view("z", on: "v"))
            + ["v", "x", "y", "z"].flatMap { Bytes.finish($0) }
        let database = FakeDatabase()
        await database.add(view: "v", on: "another")
        await database.override("create", on: "y", .reply(["ok": 0, "code": 5, "codeName": "GraphContainsCycle", "errmsg": "View cycle detected"]))
        let server = try await database.start()
        let report = try await restore(bytes, into: try await connect(server))
        #expect(server.commands.compactMap { $0["create"] } == ["v", "z", "x", "y"])
        #expect(report.objects == 2)
        #expect(report.warnings == ["The view “v” was not created: it already exists.", "The view “y” was not created: View cycle detected (GraphContainsCycle)."])
    }

    /// They could hide the restore in a transaction or change how it is stored, and are not options of a collection.
    @Test func optionsThatAreArgumentsOfTheCommand() async throws {
        let options = #"{"create":"other","capped":true,"lsid":{"id":1},"txnNumber":{"$numberLong":"1"},"autocommit":false,"startTransaction":true,"$db":"admin","writeConcern":{"w":0},"size":10}"#
        let bytes = Bytes.prelude(Bytes.collection("a", metadata: Bytes.metadata("a", options: options))) + Bytes.finish("a")
        let database = FakeDatabase(), server = try await database.start()
        try await restore(bytes, into: try await connect(server))
        #expect(server.commands.first { $0["create"] != nil } == ["create": "a", "capped": true, "size": 10, "$db": "shop"])
    }

    /// A hostile archive could ask for thousands of indexes that no server can make.
    @Test func tooManyWarnings() async throws {
        let indexes = (0..<150).map { #"{"key":{"a":{"$numberInt":"1"}},"name":"i\#($0)"}"# }
        let bytes = Bytes.prelude(Bytes.collection("a", metadata: Bytes.metadata("a", indexes: indexes))) + Bytes.finish("a")
        let database = FakeDatabase()
        await database.override("createIndexes", .reply(["ok": 0, "code": 67, "codeName": "CannotCreateIndex", "errmsg": "no"]))
        let report = try await restore(bytes, into: try await connect(try await database.start()))
        #expect(report.warnings.count == 101 && report.warnings.last == "There are 50 more problems like these.")
    }

    // MARK: Time series

    private static func weather(_ name: String, _ buckets: [[UInt8]]) -> [UInt8] {
        let options = #"{"timeseries":{"timeField":"at","granularity":"seconds"}}"#
        return Bytes.prelude(Bytes.collection("weather", type: "timeseries", metadata: Bytes.metadata("weather", type: "timeseries", options: options)))
            + Bytes.block(name, buckets) + Bytes.finish(name, buckets)
    }

    /// Whichever server made the archive, its buckets go where this one has them.
    @Test(arguments: ["system.buckets.weather", "weather"], ["8.0.4", "8.3.1"]) func timeSeries(_ source: String, _ version: String) async throws {
        let database = FakeDatabase(), server = try await database.start()
        await database.set(version: version)
        let report = try await restore(Self.weather(source, [note(1), note(2)]), into: try await connect(server))
        #expect(report == DumpReport(objects: 1, items: 2, bytes: report.bytes))
        #expect(await database.options["weather"] == ["timeseries": ["timeField": "at", "granularity": "seconds"]])
        let insert = try #require(server.commands.first { $0["insert"] != nil })
        #expect(insert["insert"] == (version == "8.0.4" ? "system.buckets.weather" : "weather") && insert["rawData"] == (version == "8.0.4" ? nil : true))
    }

    @Test func timeSeriesThatExist() async throws {
        let database = FakeDatabase(collections: ["system.buckets.weather": documents(0..<1)])
        await database.addTimeSeries("weather", [])
        let server = try await database.start(), session = try await connect(server), bytes = Self.weather("system.buckets.weather", [note(1)])
        let error = await failure { try await restore(bytes, into: session) }
        #expect(error?.kind == .unsupported && error?.message.contains("“weather”") == true && error?.message.hasSuffix("Nothing was changed.") == true)
        try await restore(bytes, into: session, RestoreOptions(replacesExisting: true))
        #expect(await database.collections["system.buckets.weather"] == notes(1..<2))
    }

    @Test func bucketsWithSeveralTypes() async throws {
        let mixed = Bytes.document(Bytes.int32("_id", 2), Bytes.bool("mixed", true)), database = FakeDatabase(), server = try await database.start()
        let report = try await restore(Self.weather("weather", [note(1), mixed, note(3)]), into: try await connect(server))
        #expect(report.items == 3 && report.warnings.isEmpty)
        // Only the ones that were refused are sent again.
        #expect(server.requests.compactMap { $0.sequences["documents"] } == [note(1) + mixed + note(3), mixed])
    }

    @Test func bucketsWithoutPermission() async throws {
        let database = FakeDatabase()
        await database.override("insert", .reply(["ok": 0, "code": 13, "codeName": "Unauthorized", "errmsg": "not authorized on shop."]))
        let session = try await connect(try await database.start())
        let error = await failure { try await restore(Self.weather("weather", [note(1)]), into: session) }
        #expect(error?.message.contains("need the role “restore”. Nothing is undone: no documents were confirmed, and 0 of 1 collection complete.") == true)
    }

    // MARK: Empty timestamps

    /// Without the option, the server puts the current time in them.
    @Test(arguments: [("8.0.4", true), ("7.0.13", true), ("7.0.12", false), ("7.3.0", false), ("6.0.17", true), ("5.0.28", false), ("4.4.29", false), ("9.0.0-rc1", true)])
    func emptyTimestamps(_ version: String, _ isKnown: Bool) async throws {
        let database = FakeDatabase(), server = try await database.start()
        await database.set(version: version)
        try await restore(archive([("a", [note(1)])]), into: try await connect(server))
        #expect(server.commands.first { $0["insert"] != nil }?["bypassEmptyTsReplacement"] == (isKnown ? true : nil))
    }

    @Test func serversThatDoNotKnowTheOption() async throws {
        let server = try await FakeServer { request in
            switch request.name {
            case "isMaster": .reply(["ismaster": true, "maxWireVersion": 25, "ok": 1])
            case "buildInfo": .reply(["version": "8.0.0", "ok": 1])
            case "listCollections": .reply(["cursor": ["firstBatch": [], "id": .int64(0), "ns": "shop.$cmd"], "ok": 1])
            case "insert" where request.command["bypassEmptyTsReplacement"] != nil: .reply(["ok": 0, "code": 303, "errmsg": "Feature not supported"])
            default: .reply(["ok": 1, "n": 1])
            }
        }
        #expect(try await restore(archive([("a", [note(1)]), ("b", [note(1)])]), into: try await connect(server)).items == 2)
        #expect(server.commands.filter { $0["insert"] != nil }.map { $0["bypassEmptyTsReplacement"] } == [true, nil, nil])
    }

    // MARK: There and back

    @Test func whatIsCopiedIsRestored() async throws {
        let source = FakeDatabase(role: .primary, collections: ["users": documents(0..<1300), "orders": documents(0..<3), "empty": [], "caf\u{E9}": [["_id": .objectID(.generate())]]])
        await source.set(options: ["validator": ["name": ["$exists": true]], "collation": ["locale": "es", "strength": 2]], of: "users")
        await source.set(indexes: [["key": ["name": 1], "name": "name_1", "unique": true, "collation": ["locale": "es", "strength": 2], "v": 2]], of: "users")
        await source.add(view: "active", on: "users", [["$match": ["at": ["$gt": .date(milliseconds: 5)], "n": .int64(1)]]])
        await source.change { $0.areSupported = true }
        let copy = try await dump(try await connect(try await source.start()))
        #expect(copy.report.warnings.isEmpty)

        let target = FakeDatabase(collections: ["users": documents(0..<1)])
        let report = try await restore(copy.bytes, into: try await connect(try await target.start()), RestoreOptions(replacesExisting: true))
        #expect(report == DumpReport(objects: 5, items: 1304, bytes: copy.report.bytes))
        #expect(await target.collections == source.collections)
        #expect(await target.indexes == source.indexes)
        for name in ["users", "active"] { #expect(await target.options[name] == source.options[name]) }
    }
}
