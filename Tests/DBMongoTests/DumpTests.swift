import DBCore
import DBLanguage
import Foundation
import Synchronization
import Testing
@testable import DBMongo

private typealias Bytes = ArchiveBytes

/// A copy, its file and what was said while it was made.
struct Dumped {
    let report: DumpReport
    let progress: [DumpProgress]
    let bytes: [UInt8]
    let inspection: DumpInspection
    /// Raw documents by the name that their blocks have in the list.
    let documents: [String: [MongoDocument]]
    let metadata: [String: MongoDocument]
}

func dump(_ session: MongoSession, _ request: DumpRequest = DumpRequest(format: .mongoArchive)) async throws -> Dumped {
    let file = try ScratchFile(), output = DumpWriter(file.descriptor), seen = Mutex<[DumpProgress]>([])
    let report = try await session.dump(request, to: output) { progress in seen.withLock { $0.append(progress) } }
    var archive = try ArchiveReader(try file.reader)
    var documents: [String: [MongoDocument]] = [:], metadata: [String: MongoDocument] = [:]
    for collection in archive.collections {
        #expect(collection.database == "shop")
        documents[collection.name] = []
        if !collection.metadata.isEmpty { metadata[collection.name] = try MongoDocument(archivedJSON: collection.metadata) }
    }
    while let event = try archive.next() {
        guard case .documents(let position, let batch) = event else { continue }
        for index in 0..<batch.count {
            documents[archive.collections[position].name]?.append(try BSONDecoder.document(batch.selecting([index]).bytes[...]))
        }
    }
    return Dumped(report: report, progress: seen.withLock { $0 }, bytes: try file.content, inspection: try MongoArchive.inspect(try file.reader),
                  documents: documents, metadata: metadata)
}

@Suite(.timeLimit(.minutes(1)))
struct DumpTests {
    private static func shop(_ role: FakeDatabase.Role = .primary) async -> FakeDatabase {
        let database = FakeDatabase(role: role, collections: ["users": documents(0..<250), "orders": documents(0..<3), "empty": []])
        await database.set(indexes: [["v": 2, "key": ["name": 1], "name": "name_1", "unique": true]], of: "users")
        await database.set(options: ["capped": true, "size": .int64(4096)], of: "orders")
        await database.set(identifier: Data((0..<16).map { UInt8($0) }), of: "orders")
        await database.add(view: "active", on: "users", [["$match": ["active": true]]])
        await database.change { $0.areSupported = role != .standalone }
        return database
    }

    @Test func theWholeDatabase() async throws {
        let database = await Self.shop()
        let server = try await database.start()
        let session = try await connect(server, purpose: .interactive(readOnly: true))
        let copy = try await dump(session)
        #expect(copy.report == DumpReport(objects: 4, items: 253, bytes: Int64(copy.bytes.count)))
        #expect(copy.documents == ["users": documents(0..<250), "orders": documents(0..<3), "empty": [], "active": []])
        #expect(copy.metadata["users"] == [
            "indexes": [["v": 2, "key": ["_id": 1], "name": "_id_"], ["v": 2, "key": ["name": 1], "name": "name_1", "unique": true]],
            "collectionName": "users", "type": "collection",
        ])
        #expect(copy.metadata["orders"]?["options"] == ["capped": true, "size": .int64(4096)])
        #expect(copy.metadata["orders"]?["uuid"] == "000102030405060708090a0b0c0d0e0f")
        #expect(copy.metadata["active"] == ["options": ["viewOn": "users", "pipeline": [["$match": ["active": true]]]], "indexes": [], "collectionName": "active", "type": "view"])
        #expect(copy.inspection == DumpInspection(format: .mongoArchive, engine: .mongodb, source: "MongoDB 8.0.4", database: "shop",
                                                  objects: ["active", "empty", "orders", "users"]))
        #expect(await database.openCursors == 0)
        #expect(server.protocolErrors.isEmpty)

        #expect(copy.progress.last == DumpProgress(completedObjects: 4, totalObjects: 4, bytes: copy.report.bytes))
        #expect(copy.progress.contains { $0.current == "users" && $0.completedObjects == 3 && $0.totalObjects == 4 })
        #expect(zip(copy.progress, copy.progress.dropFirst()).allSatisfy { $0.bytes <= $1.bytes && $0.completedObjects <= $1.completedObjects })
    }

    /// Everything after the list is what the format says, byte by byte.
    @Test func theBytes() async throws {
        let database = FakeDatabase(collections: ["a": [["_id": 1]], "b": []])
        let copy = try await dump(try await connect(try await database.start(), purpose: .agent(readOnly: true)))
        let document = Bytes.document(Bytes.int32("_id", 1))
        let end = Bytes.block("a", [document]) + Bytes.finish("a", [document]) + Bytes.block("b", []) + Bytes.finish("b")
        #expect(copy.bytes.starts(with: Bytes.magic) && Array(copy.bytes.suffix(end.count + 4)) == Bytes.end + end)
    }

    /// Bytes that this app would write in another way, or could not even read, arrive as the server sent them.
    @Test func documentsAreNotEncodedAgain() async throws {
        // A regular expression with its options out of order, twice the same field, and a type that does not exist yet.
        let strange = Bytes.document([0x0B, 0x72, 0, 0x61, 0, 0x78, 0x69, 0], Bytes.int32("a", 1), Bytes.int32("a", 2), [0x55, 0x7A, 0, 9, 9, 9])
        let database = FakeDatabase(collections: ["odd": []])
        await database.override("find", .raw { id in
            let batch = Bytes.document([0x03, 0x30, 0] + strange)
            let cursor = Bytes.document([0x04] + Array("firstBatch".utf8) + [0] + batch, Bytes.int64("id", 0), Bytes.string("ns", "shop.odd"))
            let body = Bytes.document([0x03] + Array("cursor".utf8) + [0] + cursor, Bytes.int32("ok", 1))
            return [Int32(21 + body.count), 1, id, 2013, 0].flatMap { Bytes.little($0) } + [0] + body
        })
        let file = try ScratchFile(), session = try await connect(try await database.start())
        let report = try await session.dump(DumpRequest(format: .mongoArchive), to: DumpWriter(file.descriptor)) { _ in }
        #expect(report.items == 1)
        #expect(try file.content.suffix(Bytes.finish("odd").count + 4 + strange.count).starts(with: strange))
        #expect(try file.content.suffix(Bytes.finish("odd").count) == Bytes.finish("odd", [strange])[...])
    }

    // MARK: What to copy

    @Test func chosenObjects() async throws {
        let session = try await connect(try await Self.shop().start())
        let objects = [ObjectRef(name: "active", kind: .view), ObjectRef(name: "orders", kind: .collection), ObjectRef(name: "orders", kind: .collection)]
        #expect(try await dump(session, DumpRequest(format: .mongoArchive, objects: objects)).documents == ["active": [], "orders": documents(0..<3)])
        let missing = DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "nothing", kind: .collection)] + objects)
        #expect(await failure { try await dump(session, missing) }?.message == "The database “shop” does not have “nothing”. (NamespaceNotFound)")
        #expect(await failure { try await dump(session, DumpRequest(format: .sql)) }?.kind == .unsupported)
    }

    @Test func structureOnly() async throws {
        let server = try await Self.shop().start()
        let copy = try await dump(try await connect(server), DumpRequest(format: .mongoArchive, content: .structureOnly))
        #expect(copy.report.items == 0 && copy.report.objects == 4 && copy.report.warnings.isEmpty)
        #expect(copy.documents.values.allSatisfy(\.isEmpty) && copy.metadata.count == 4)
        #expect(!server.commands.contains { $0["find"] != nil })
    }

    @Test func dataOnly() async throws {
        let session = try await connect(try await Self.shop().start())
        let copy = try await dump(session, DumpRequest(format: .mongoArchive, content: .dataOnly))
        #expect(copy.documents == ["users": documents(0..<250), "orders": documents(0..<3), "empty": []])
        #expect(copy.metadata.isEmpty && copy.report.warnings.isEmpty)
        let view = DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "active", kind: .view)], content: .dataOnly)
        #expect(try await dump(session, view).report.warnings == ["The view “active” is not in the copy, because it has no data of its own."])

        let many = FakeDatabase(), names = (0..<150).map { "view \($0)" }
        for name in names { await many.add(view: name, on: "users") }
        let views = DumpRequest(format: .mongoArchive, objects: names.map { ObjectRef(name: $0, kind: .view) }, content: .dataOnly)
        let warnings = try await dump(try await connect(try await many.start()), views).report.warnings
        #expect(warnings.count == 101 && warnings.last == "There are 50 more problems like these.")
    }

    @Test func systemCollections() async throws {
        let names = ["users", "system.js", "system.views", "system.profile"]
        let database = FakeDatabase(collections: Dictionary(uniqueKeysWithValues: names.map { ($0, documents(0..<1)) }))
        await database.set(role: .primary)
        await database.change { $0.areSupported = true }
        let copy = try await dump(try await connect(try await database.start()))
        #expect(Set(copy.documents.keys) == ["users", "system.js"])
        #expect(copy.report.warnings.isEmpty)
        #expect(copy.inspection.warnings == ["It brings JavaScript code that the server can run: “system.js”."])
    }

    @Test func anEmptyDatabase() async throws {
        let copy = try await dump(try await connect(try await FakeDatabase().start()))
        #expect(copy.report.objects == 0 && copy.report.warnings == ["The database “shop” has no collections."])
        #expect(copy.inspection.objects.isEmpty && copy.inspection.database == nil)
    }

    /// Servers keep them in the database `admin`, so nothing in the collections of this one says that it has some.
    @Test func usersAndRoles() async throws {
        let known = ["Users and roles are not in the copy."]
        let unknown = ["Users and roles are never in the copy, and the user who made it could not check whether the database has any."]
        for (users, roles, expected) in [([["user": "app"]], [], known), ([], [["role": "auditor"]], known), ([], [], [])] as [([MongoDocument], [MongoDocument], [String])] {
            let database = await Self.shop()
            await database.surround { ($0.users, $0.roles) = (users, roles) }
            let server = try await database.start(), session = try await connect(server, purpose: .interactive(readOnly: true))
            let copy = try await dump(session)
            #expect(copy.report.warnings == expected && copy.inspection.warnings == expected)
            // Without more options: they would bring the credentials.
            #expect(server.commands.filter { $0["usersInfo"] != nil || $0["rolesInfo"] != nil }.allSatisfy { $0.body.count == 1 && $0.first?.value == 1 })

            // Whoever chose some collections, or only the data, did not ask for them.
            let asked = server.commands.count { $0["usersInfo"] != nil }
            #expect(try await dump(session, DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "users", kind: .collection)])).report.warnings.isEmpty)
            #expect(try await dump(session, DumpRequest(format: .mongoArchive, content: .dataOnly)).report.warnings.isEmpty)
            #expect(server.commands.count { $0["usersInfo"] != nil } == asked)
        }
        // Atlas never answers.
        let atlas = await Self.shop()
        await atlas.override("usersInfo", .reply(["ok": 0, "code": 8000, "codeName": "AtlasError", "errmsg": "command usersInfo is not supported"]))
        let copy = try await dump(try await connect(try await atlas.start()))
        #expect(copy.report.warnings == unknown && copy.inspection.warnings == unknown)

        let admin = FakeDatabase(collections: ["system.users": documents(0..<1), "system.version": documents(0..<1)]), file = try ScratchFile()
        let session = try await connect(try await admin.start(), database: "admin")
        let report = try await session.dump(DumpRequest(format: .mongoArchive), to: DumpWriter(file.descriptor)) { _ in }
        #expect(report.objects == 0 && report.warnings.contains(known[0]))
    }

    /// Their buckets, as `mongodump` does. From MongoDB 8.3 on, there is no other collection for them.
    @Test(arguments: [("8.0.4", "system.buckets.weather"), ("8.3.0", "weather")]) func timeSeries(_ version: String, _ source: String) async throws {
        let buckets: [MongoDocument] = [["_id": 1, "control": ["version": 2], "data": [:]]]
        for content in DumpContent.allCases {
            let database = FakeDatabase(collections: ["system.buckets.weather": []])
            await database.addTimeSeries("weather", [])
            await database.set(buckets, of: source)
            await database.set(version: version)
            let server = try await database.start()
            let copy = try await dump(try await connect(server), DumpRequest(format: .mongoArchive, content: content))
            // Without its definition the documents would be useless.
            #expect(copy.metadata["weather"]?["options"] == ["timeseries": ["timeField": "at", "metaField": "sensor"]])
            #expect(copy.documents == ["weather": content == .structureOnly ? [] : buckets])
            if content != .structureOnly {
                #expect(server.commands.first { $0["find"] != nil }?.body["find"] == .string(source))
                #expect(server.commands.first { $0["find"] != nil }?["rawData"] == (version == "8.3.0" ? true : nil))
            }
            #expect(try Bytes.undeclaredBlocks(copy.bytes).isEmpty, "\(content)")
        }
    }

    // MARK: Privileges

    @Test func privilegesOnCollectionsOnly() async throws {
        let database = await Self.shop()
        await database.set(hasDatabasePrivileges: false)
        let session = try await connect(try await database.start())
        let copy = try await dump(session)
        #expect(copy.report.warnings == [
            "The user who made the copy can only see the collections that it may read. If the database has others, they are not in the copy.",
            "Not in the copy, because the user who made it cannot read how they are defined: “active”.",
            "Users and roles are never in the copy, and the user who made it could not check whether the database has any.",
            "The copy does not have the options of “empty”, “orders” and “users”: this user cannot read them.",
            "The copy does not have the indexes of “empty”, “orders” and “users”: this user cannot read them.",
        ])
        #expect(copy.documents == ["users": documents(0..<250), "orders": documents(0..<3), "empty": []])
    }

    @Test func collectionsThatCannotBeRead() async throws {
        let database = await Self.shop()
        await database.override("find", on: "orders", .reply(["ok": 0, "code": 13, "codeName": "Unauthorized", "errmsg": "not authorized"]))
        let session = try await connect(try await database.start())
        let copy = try await dump(session)
        #expect(copy.documents == ["active": [], "empty": [], "users": documents(0..<250)] && copy.report.objects == 3)
        #expect(copy.report.warnings == ["Not in the copy, because the user who made it cannot read their documents: “orders”."])
        // When it was asked for by its name, that is an error.
        let request = DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "orders", kind: .collection)])
        #expect(await failure { try await dump(session, request) }?.kind == .server)
    }

    // MARK: One instant

    @Test(arguments: [FakeDatabase.Role.primary, .mongos]) func everythingIsOfOneInstant(_ role: FakeDatabase.Role) async throws {
        let database = await Self.shop(role)
        let server = try await database.start()
        #expect(try await dump(try await connect(server)).report.warnings.isEmpty)
        // The other ones only ask whether a collection can be read.
        let finds = server.commands.filter { $0["find"] != nil && $0["limit"] == nil }
        #expect(finds.map { $0["readConcern"] } == [["level": "snapshot"]] + Array(repeating: ["level": "snapshot", "atClusterTime": .timestamp(seconds: 1_700_000_000, increment: 3)], count: 2))
        // Cursors belong to the session that opened them, and it is the same for all.
        let sessions = Set(server.commands.filter { $0["find"] != nil && $0["limit"] == nil || $0["getMore"] != nil }.map { $0["lsid"] })
        #expect(sessions.count == 1 && sessions.first != .some(nil))
    }

    @Test func changesMadeMeanwhileAreNotCopied() async throws {
        let database = await Self.shop()
        let server = try await database.start()
        let session = try await connect(server)
        let file = try ScratchFile()
        let report = try await session.dump(DumpRequest(format: .mongoArchive), to: DumpWriter(file.descriptor)) { progress in
            // The collection that comes next changes.
            guard progress.current == "orders" else { return }
            let done = DispatchSemaphore(value: 0)
            Task { await database.set(documents(0..<9), of: "users"); done.signal() }
            done.wait()
        }
        #expect(report.items == 253 && report.warnings.isEmpty)
    }

    private static let severalInstants = "The copy is not of one instant: this server cannot give one. Changes that were made meanwhile may be in some documents and not in others."

    @Test func serversWithoutSnapshots() async throws {
        let alone = try await Self.shop(.standalone).start()
        #expect(try await dump(try await connect(alone)).report.warnings == [Self.severalInstants])
        #expect(!alone.commands.contains { $0["readConcern"] != nil || $0["lsid"] != nil })

        let old = await Self.shop()
        await old.set(version: "4.4.29")
        let oldServer = try await old.start()
        #expect(try await dump(try await connect(oldServer)).report.warnings == [Self.severalInstants])
        #expect(!oldServer.commands.contains { $0["readConcern"] != nil })

        // Compatible servers: one refuses the option, and another one does nothing with it.
        for change in [{ $0.areSupported = false }, { $0.areIgnored = true }] as [@Sendable (inout FakeDatabase.Snapshots) -> Void] {
            let database = await Self.shop()
            await database.change(change)
            let copy = try await dump(try await connect(try await database.start()))
            #expect(copy.report.warnings == [Self.severalInstants] && copy.report.items == 253)
        }
    }

    @Test func collectionsWithoutSnapshots() async throws {
        let database = await Self.shop()
        await database.change { $0.unsupportedCollections = ["orders"] }
        let copy = try await dump(try await connect(try await database.start()))
        #expect(copy.report.items == 253)
        #expect(copy.report.warnings == ["Not all the copy is of one instant. The server could not give it for “orders”, which may have later changes than the rest."])
    }

    /// Servers forget old instants after some minutes. The collection is read again, and the file has it only once.
    @Test func snapshotsThatExpire() async throws {
        let database = await Self.shop()
        await database.set(documents(0..<1250), of: "users")
        let session = try await connect(try await database.start())
        let file = try ScratchFile(), seen = Mutex(false)
        let report = try await session.dump(DumpRequest(format: .mongoArchive), to: DumpWriter(file.descriptor)) { progress in
            // After the first batch of `users`.
            guard progress.current == "users", progress.bytes > 6000, seen.withLock({ let isFirst = !$0; $0 = true; return isFirst }) else { return }
            let done = DispatchSemaphore(value: 0)
            Task { await database.change { $0.areGone = true }; done.signal() }
            done.wait()
        }
        #expect(try report.items == 1253 && report.bytes == Int64(file.content.count))
        #expect(report.warnings.first?.contains("“users”") == true && report.warnings.count == 1)
        var archive = try ArchiveReader(try file.reader), count = 0
        while let event = try archive.next() { if case .documents(_, let batch) = event { count += batch.count } }
        #expect(count == 1253)
        #expect(await database.openCursors == 0)
    }

    // MARK: Problems

    @Test func aFailureStopsTheCopy() async throws {
        let database = await Self.shop()
        await database.override("getMore", .reply(["ok": 0, "code": 43, "codeName": "CursorNotFound", "errmsg": "cursor not found"]))
        let session = try await connect(try await database.start())
        #expect(await failure { try await dump(session) } == .server(ServerError(message: "cursor not found", code: "CursorNotFound")))
        await database.override("getMore", .hangUp)
        #expect(await failure { try await dump(session) }?.kind == .connection)
    }

    @Test func cancelling() async throws {
        let database = FakeDatabase(collections: ["a": documents(0..<2), "slow": []])
        let session = try await connect(try await database.start())
        for stop in [{ (_: Task<DBError?, Never>) in await session.cancel() }, { $0.cancel() }] as [@Sendable (Task<DBError?, Never>) async -> Void] {
            let task = Task { await failure { try await dump(session) } }
            try await eventually { await database.slowOperationCount == 1 }
            await stop(task)
            #expect(await task.value == .cancelled)
        }
        #expect(await database.killedOperations.count == 2)
        try await session.ping()
    }

    @Test func malformedBatches() async throws {
        for batch in ["05300000000000000000", "0330000400000000", "033000FFFFFF7F00", "0330000500000001", "0330", "033000"] {
            let database = FakeDatabase(collections: ["a": []])
            let content = try #require([UInt8](hex: batch))
            await database.override("find", .raw { id in
                let list = Bytes.document(content), cursor = Bytes.document([0x04] + Array("firstBatch".utf8) + [0] + list, Bytes.int64("id", 0))
                let body = Bytes.document([0x03] + Array("cursor".utf8) + [0] + cursor, Bytes.int32("ok", 1))
                return [Int32(21 + body.count), 1, id, 2013, 0].flatMap { Bytes.little($0) } + [0] + body
            })
            let session = try await connect(try await database.start())
            #expect(await failure { try await dump(session) }?.kind == .protocolViolation, "\(batch)")
            #expect(await !session.isAlive)
        }
    }
}
