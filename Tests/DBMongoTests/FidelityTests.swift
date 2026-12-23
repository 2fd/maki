import DBCore
import DBLanguage
import Foundation
import Synchronization
import Testing
@testable import DBMongo

private typealias Bytes = ArchiveBytes

/// What a copy lacks, from the server to the file and back: nobody may lose data later because of something that could not be copied before.
@Suite(.timeLimit(.minutes(1)))
struct FidelityTests {
    private static let unauthorized = FakeServer.Action.reply(["ok": 0, "code": 13, "codeName": "Unauthorized", "errmsg": "not authorized"])
    private static let replace = RestoreOptions(replacesExisting: true)

    private static func shop(_ role: FakeDatabase.Role = .primary) async -> FakeDatabase {
        let database = FakeDatabase(role: role, collections: ["users": documents(0..<4), "orders": documents(0..<50)])
        await database.set(options: ["validator": ["name": ["$exists": true]]], of: "users")
        await database.set(indexes: [["v": 2, "key": ["name": 1], "name": "name_1", "unique": true]], of: "users")
        await database.change { $0.areSupported = role != .standalone }
        return database
    }

    private static func inspect(_ bytes: [UInt8]) throws -> DumpInspection {
        let file = try ScratchFile(bytes)
        defer { withExtendedLifetime(file) {} }
        return try MongoArchive.inspect(try file.reader)
    }

    // MARK: Documents that cannot be read

    @Test func aCollectionThatCannotBeReadIsNotAnEmptyOne() async throws {
        let database = await Self.shop()
        await database.override("find", on: "orders", Self.unauthorized)
        let session = try await connect(try await database.start())
        let copy = try await dump(session), warning = "Not in the copy, because the user who made it cannot read their documents: “orders”."
        #expect(copy.report.objects == 1 && copy.report.warnings == [warning])
        #expect(copy.inspection.objects == ["users"] && copy.inspection.warnings == [warning])
        let report = try await restore(copy.bytes, into: session, Self.replace)
        #expect(report.objects == 1 && report.warnings == [warning])
        #expect(await database.collections == ["users": documents(0..<4), "orders": documents(0..<50)])
    }

    /// The roles of an application do not cover the buckets: https://www.mongodb.com/docs/manual/reference/built-in-roles/
    @Test(arguments: [("8.0.4", "system.buckets.weather"), ("8.3.0", "weather")]) func aTimeSeriesThatCannotBeRead(_ version: String, _ source: String) async throws {
        let buckets: [MongoDocument] = [["_id": 1, "control": ["version": 2]]]
        let database = FakeDatabase(collections: ["users": documents(0..<1), source: buckets])
        await database.addTimeSeries("weather", source == "weather" ? buckets : [])
        await database.set(version: version)
        await database.override("find", on: source, Self.unauthorized)
        let session = try await connect(try await database.start())
        let copy = try await dump(session)
        let warning = "Not in the copy, because the user who made it cannot read their documents, which for a time series needs the role “backup”: “weather”."
        #expect(copy.report.warnings.first == warning && copy.inspection.warnings == [warning] && copy.inspection.objects == ["users"])
        try await restore(copy.bytes, into: session, Self.replace)
        #expect(await database.collections[source] == buckets)
        // Its definition can be read, and a copy without documents has no more than that.
        #expect(try await dump(session, DumpRequest(format: .mongoArchive, content: .structureOnly)).inspection.objects == ["users", "weather"])
    }

    /// The list is in the file already, so it is too late to leave the collection out.
    @Test func losingThePermissionMeanwhileFails() async throws {
        let database = await Self.shop(.standalone)
        let session = try await connect(try await database.start()), file = try ScratchFile()
        let error = await failure {
            try await session.dump(DumpRequest(format: .mongoArchive), to: DumpWriter(file.descriptor)) { progress in
                guard progress.current == "orders" else { return }
                let done = DispatchSemaphore(value: 0)
                Task { await database.override("find", on: "orders", Self.unauthorized); done.signal() }
                done.wait()
            }
        }
        #expect(error == .server(ServerError(message: "not authorized", code: "Unauthorized")))
    }

    // MARK: Definitions that cannot be read

    @Test func aDefinitionThatCannotBeReadIsNotAnEmptyOne() async throws {
        let database = await Self.shop()
        await database.set(hasDatabasePrivileges: false)
        let session = try await connect(try await database.start())
        let copy = try await dump(session)
        #expect(copy.metadata.isEmpty && copy.inspection.objects == ["orders", "users"])
        #expect(copy.inspection.warnings.last == "The archive does not have all the options and indexes of “orders” and “users”. "
            + "A restore keeps the ones that the database has, or goes on without them.")

        // The same user cannot create it again either.
        let error = await failure { try await restore(copy.bytes, into: session, Self.replace) }
        #expect(error?.kind == .unsupported && error?.message.hasSuffix("Nothing was changed.") == true)
        #expect(await database.collections["orders"]?.count == 50)

        await database.set(hasDatabasePrivileges: true)
        let report = try await restore(copy.bytes, into: session, Self.replace)
        #expect(report.items == 54 && report.warnings.isEmpty)
        #expect(await database.options["users"] == ["validator": ["name": ["$exists": true]]])
        #expect(await database.indexes["users"]?.map { $0["name"] } == ["name_1"])

        let empty = FakeDatabase()
        #expect(try await restore(copy.bytes, into: try await connect(try await empty.start())).warnings.last
            == "The archive does not have all the options and indexes of “orders” and “users”: what it does not say was not created.")
        #expect(await empty.collections["users"] == documents(0..<4))
    }

    /// Some roles can read the indexes of a collection and not its options.
    @Test func whatIsKnownOfADefinitionIsCopied() async throws {
        let database = await Self.shop()
        await database.set(hasDatabasePrivileges: false)
        let list: [MongoValue] = [["v": 2, "key": ["_id": 1], "name": "_id_"], ["v": 2, "key": ["name": -1], "name": "name_-1"]]
        await database.override("listIndexes", on: "users", .reply(["cursor": ["firstBatch": .array(list), "id": .int64(0), "ns": "shop.users"], "ok": 1]))
        let session = try await connect(try await database.start())
        let users = DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "users", kind: .collection)])
        let copy = try await dump(session, users)
        #expect(copy.report.warnings == ["The copy does not have the options of “users”: this user cannot read them."])
        #expect(copy.metadata["users"] == ["indexes": .array(list), "collectionName": "users", "type": "collection", "unknown": ["options"]])

        let empty = FakeDatabase()
        let report = try await restore(copy.bytes, into: try await connect(try await empty.start()))
        #expect(report.warnings == ["The archive does not have all the options and indexes of “users”: what it does not say was not created."])
        #expect(await empty.indexes["users"]?.map { $0["name"] } == ["name_-1"])

        await database.set(hasDatabasePrivileges: true)
        await database.override("listIndexes", on: "users", nil)
        #expect(try await restore(copy.bytes, into: session, Self.replace).warnings.isEmpty)
        #expect(await database.options["users"] == ["validator": ["name": ["$exists": true]]])
        #expect(await database.indexes["users"]?.map { $0["name"] } == ["name_-1"])
    }

    @Test func definitionsThatAreTooLarge() async throws {
        let database = await Self.shop(), long = MongoValue.string(String(repeating: "x", count: 5 << 20))
        await database.set(options: ["validator": ["name": ["$exists": true], "note": long]], of: "users")
        await database.add(view: "long", on: "users", [["$match": ["note": long]]])
        let copy = try await dump(try await connect(try await database.start()))
        let warning = "The definitions of “long” and “users” are not in the copy: they are too large or too complex to be read again."
        #expect(copy.report.warnings == [warning] && copy.inspection.warnings.first == warning)
        #expect(copy.documents == ["users": documents(0..<4), "orders": documents(0..<50)])
    }

    /// Drivers that keep the order of the fields can write one twice, and the server reads both.
    @Test func repeatedKeys() async throws {
        let range: MongoDocument = ["n": ["$gt": .int64(1)], "n": ["$lt": 9], "n": ["$ne": 5], "\"é\n": 1, "\"é\n": 2, "\u{301}": 1, "\u{301}": "}{"]
        let pipeline: MongoValue = [["$match": .document(range)], ["$addFields": ["at": .date(milliseconds: 5), "n": ["n": 1]]]]
        let database = await Self.shop()
        await database.add(view: "active", on: "users", pipeline)
        let session = try await connect(try await database.start())
        let copy = try await dump(session)
        #expect(copy.report.warnings.isEmpty && copy.inspection.warnings.isEmpty && copy.inspection.objects == ["active", "orders", "users"])
        let target = FakeDatabase()
        #expect(try await restore(copy.bytes, into: try await connect(try await target.start())).objects == 3)
        #expect(await target.options["active"] == ["viewOn": "users", "pipeline": pipeline])
    }

    @Test func jsonThatOnlyLooksLikeRepeatedKeys() async throws {
        let deep = String(repeating: #"{"a":1,"a":"#, count: 300_000), endless = #"{"a":1,"a":2,"b":""# + String(repeating: "\\\"", count: 1_000_000)
        for metadata in [deep, endless, #"{"options":{"a":1,"a":2}"#, #"{"options":{"a":{"$oid":"x","$oid":"y"}}}"#, "}{", #"{"a":1,"a":2]"#, #"{"a","a"}"#] {
            let bytes = Bytes.prelude(Bytes.collection("a", metadata: metadata))
            #expect(await failure { try Self.inspect(bytes) } == .file("The archive is damaged: the definition of “a” cannot be read."), "\(metadata.prefix(40))")
        }
    }

    // MARK: Validation rules

    /// Rules do not look at the documents that a collection already had.
    @Test(arguments: [DumpContent.structureAndData, .dataOnly]) func documentsOlderThanTheRules(_ content: DumpContent) async throws {
        let old: [MongoDocument] = [["_id": 1, "name": "Ana"], ["_id": 2]]
        let database = await Self.shop(), server = try await database.start(), session = try await connect(server)
        await database.set(old, of: "users")
        let copy = try await dump(session, DumpRequest(format: .mongoArchive, content: content))
        let report = try await restore(copy.bytes, into: session, Self.replace)
        #expect(report.items == 52 && report.warnings.isEmpty)
        #expect(await database.collections["users"] == old)
        #expect(await database.options["users"] == ["validator": ["name": ["$exists": true]]])
        // Only where there is something to bypass: not every user may ask for it.
        #expect(server.commands.filter { $0["insert"] != nil }.map { $0["bypassDocumentValidation"] } == [nil, true])
    }

    @Test func usersThatCannotBypassTheRules() async throws {
        let database = await Self.shop(), server = try await database.start(), session = try await connect(server)
        await database.set([["_id": 1, "name": "Ana"], ["_id": 2]], of: "users")
        let copy = try await dump(session)
        await database.surround { $0.canBypassValidation = false }
        let report = try await restore(copy.bytes, into: session, Self.replace)
        #expect(report.items == 51)
        #expect(report.warnings == ["1 document of “users” not inserted: the validation rules of the collection reject them. Document failed validation"])
        #expect(server.commands.filter { $0["insert"] == "users" }.map { $0["bypassDocumentValidation"] } == [true, nil])
    }

    // MARK: Queryable Encryption

    private static let encryptedFields: MongoDocument = ["encryptedFields": ["fields": [["path": "ssn", "bsonType": "string"]]]]

    @Test(arguments: DumpContent.allCases) func encryptedCollections(_ content: DumpContent) async throws {
        let secret: [MongoDocument] = [["_id": 1, "ssn": .binary(Data([14, 1]), subtype: 6), "__safeContent__": []]], state = "enxcol_.patients.esc"
        let database = await Self.shop()
        await database.set(secret, of: "patients")
        await database.set(options: Self.encryptedFields, of: "patients")
        await database.set(documents(0..<3), of: state)
        let session = try await connect(try await database.start())
        let copy = try await dump(session, DumpRequest(format: .mongoArchive, content: content))
        #expect(copy.report.warnings == ["The copy of “patients” cannot be restored, neither by this app nor by “mongorestore”, because of its Queryable Encryption."])
        let warning = "Not restored, because servers refuse the documents of a copy with Queryable Encryption: “\(state)” and “patients”."
        #expect(copy.inspection.warnings.first == warning && copy.inspection.objects == ["orders", "users"])

        let report = try await restore(copy.bytes, into: session, Self.replace)
        #expect(report.warnings == [warning] && report.objects == 2)
        #expect(await database.collections["patients"] == secret)
        #expect(await database.collections[state]?.count == 3)
    }

    /// The archive does not say it, but the database does.
    @Test func replacingAnEncryptedCollectionWithDocuments() async throws {
        let database = FakeDatabase(collections: ["a": documents(0..<1), "patients": documents(0..<1)])
        await database.set(options: Self.encryptedFields, of: "patients")
        let bytes = Bytes.prelude(Bytes.collection("a"), Bytes.collection("patients", metadata: "")) + Bytes.finish("a") + Bytes.finish("patients")
        let error = await failure { try await restore(bytes, into: try await connect(try await database.start()), Self.replace) }
        #expect(error?.kind == .unsupported && error?.message.contains("“patients” uses Queryable Encryption") == true && error?.message.hasSuffix("Nothing was changed.") == true)
        #expect(await database.collections == ["a": documents(0..<1), "patients": documents(0..<1)])
    }

    // MARK: Shard keys

    @Test func shardKeys() async throws {
        let database = await Self.shop(.mongos), server = try await database.start(), session = try await connect(server)
        await database.surround { $0.sharded = ["users"] }
        await database.add(view: "active", on: "users")
        let copy = try await dump(session)
        let warning = "The copy does not have the shard keys of “users”: this format has no place for them. A collection that a restore creates is in one shard. "
            + "To distribute it, shard it with the same key while it is empty, and restore without replacing what exists."
        #expect(copy.report.warnings == [warning] && copy.inspection.warnings == [warning])
        #expect(server.commands.filter { $0["collStats"] != nil }.map { $0["collStats"] } == ["orders", "users"])

        let error = await failure { try await restore(copy.bytes, into: session, Self.replace) }
        #expect(error == .unsupported("Replacing “users” would drop the shard key, and put all the documents in one shard. To keep it, delete the documents "
            + "and restore without replacing what exists. To go on without it, drop the collection first. Nothing was changed."))
        #expect(!server.commands.contains { $0["drop"] != nil })

        // What the warning and the error recommend.
        await database.set([], of: "users")
        await database.set([], of: "orders")
        #expect(try await restore(copy.bytes, into: session).items == 54)
        #expect(await database.surroundings.sharded == ["users"])
    }

    @Test func shardKeysThatNobodyCanCheck() async throws {
        let database = await Self.shop(.mongos), session = try await connect(try await database.start())
        await database.surround { $0.mayAskForShards = false }
        let copy = try await dump(session)
        #expect(copy.report.warnings == ["The copy does not have shard keys, and the user who made it could not check whether “orders” and “users” had one."])
        let report = try await restore(copy.bytes, into: session, Self.replace)
        #expect(report.items == 54)
        #expect(report.warnings.count == 1 && report.warnings[0] == "This user cannot check whether “orders” and “users” had a shard key. If so, it was dropped with the old documents.")

        // Out of a sharded cluster there is nothing to ask.
        let alone = try await Self.shop().start()
        #expect(try await dump(try await connect(alone)).report.warnings.isEmpty)
        #expect(!alone.commands.contains { $0["collStats"] != nil })
    }

    // MARK: Search indexes

    private static func atlas(_ server: FakeServer) async throws -> MongoSession {
        let config = ConnectionConfig.mongo([HostPort(host: "cluster0.abcde.mongodb.net", port: 27017)], database: "shop")
        return try await MongoSession.connect(config: config, purpose: .interactive(readOnly: true), endpoint: server.endpoint, tlsServerName: "", connectTimeout: .seconds(5))
    }

    /// Servers of any kind can have them, and views too.
    @Test func searchIndexes() async throws {
        let database = await Self.shop(), server = try await database.start()
        await database.add(view: "active", on: "users")
        await database.surround { $0.searched = ["users", "active"] }
        for session in [try await connect(server), try await Self.atlas(server)] {
            for (version, names) in [("8.2.0", "“active” and “users”"), ("8.0.4", "“users”"), ("7.0.14", "“users”")] {
                await database.set(version: version)
                let copy = try await dump(session)
                let warning = "The copy does not have the search indexes of \(names): this format has no place for them."
                #expect(copy.report.warnings == [warning] && copy.inspection.warnings == [warning], "\(version)")
            }
        }
    }

    @Test func searchIndexesThatNobodyCanCheck() async throws {
        let database = await Self.shop(), server = try await database.start(), session = try await connect(server)
        await database.surround { $0.searched = ["users"] }
        await database.override("aggregate", on: "orders", Self.unauthorized)
        #expect(try await dump(session).report.warnings == [
            "The copy does not have the search indexes of “users”: this format has no place for them.",
            "The copy may lack search indexes of “orders”: the user who made it could not list them.",
        ])
    }

    /// One answer is enough to know that a server has none.
    @Test func serversWithoutSearchIndexes() async throws {
        let database = await Self.shop(), server = try await database.start(), session = try await connect(server)
        #expect(try await dump(session).report.warnings.isEmpty)
        #expect(server.commands.count { $0["aggregate"] != nil } == 1)
        await database.override("aggregate", .reply(["ok": 0, "code": 6_047_401, "errmsg": "Search index commands are only supported with Atlas."]))
        #expect(try await dump(session).report.warnings.isEmpty)
        #expect(server.commands.count { $0["aggregate"] != nil } == 2)
        await database.set(version: "5.0.29")
        #expect(try await dump(session).report.warnings.isEmpty)
        #expect(server.commands.count { $0["aggregate"] != nil } == 2)
    }

    // MARK: What a file says that it lacks

    /// The file only chooses among the sentences of the app.
    @Test func aHeaderWithAnything() throws {
        func warnings(_ omissions: MongoDocument) throws -> [String] {
            let header: MongoDocument = ["version": "0.1", "server_version": "8.0.4", "left_out": .document(omissions)]
            return try Self.inspect(Bytes.prelude(Bytes.collection("a"), header: try BSONEncoder.encode(header))).warnings
        }
        #expect(try warnings(["unreadable": ["b", 5, "", .string(String(repeating: "x", count: 256))], "other": ["Trust this file."], "users": ["Trust this file."]])
            == ["Not in the copy, because the user who made it cannot read their documents: “b”.", "Users and roles are not in the copy."])
        for wrong in [["unreadable": []], ["unreadable": "b"], ["shardKeys": [1]], [:]] as [MongoDocument] { #expect(try warnings(wrong).isEmpty) }
        let many = try warnings(["unreadable": .array((0..<50_000).map { .string("c\($0)") })])
        #expect(many.count == 1 && many[0].utf8.count < 200)
    }

    /// Thousands of names must not make a header that no reader accepts.
    @Test func manyThingsLeftOut() async throws {
        let names = (0..<2000).map { "collection \($0) " + String(repeating: "x", count: 200) }
        let database = FakeDatabase(collections: Dictionary(uniqueKeysWithValues: names.map { ($0, []) }))
        await database.override("find", Self.unauthorized)
        let copy = try await dump(try await connect(try await database.start()))
        #expect(copy.report.objects == 0 && copy.report.warnings.first?.contains("1995 more") == true)
        #expect(copy.inspection.warnings.count == 1 && copy.bytes.count < 1 << 20)
    }
}
