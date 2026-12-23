import DBCore
import DBLanguage
import Testing
@testable import DBMongo

/// Staged changes (DAT-4, DAT-5, DOC-3).
struct EditingTests {
    private static let users = ObjectRef(name: "users", kind: .collection)
    private static let oid = "65f1a0b2c3d4e5f601234567"

    private func changes(_ changes: [RowChange], columns: [ColumnInfo] = [], in object: ObjectRef = users) -> ChangeSet {
        ChangeSet(object: object, columns: columns, changes: changes)
    }

    private let columns = [
        ColumnInfo(name: "_id", typeName: "objectId", kind: .other, isPrimaryKey: true), ColumnInfo(name: "name", typeName: "string", kind: .text),
        ColumnInfo(name: "age", typeName: "int", kind: .integer), ColumnInfo(name: "visits", typeName: "long", kind: .integer),
        ColumnInfo(name: "score", typeName: "double", kind: .decimal), ColumnInfo(name: "price", typeName: "decimal", kind: .decimal),
        ColumnInfo(name: "born", typeName: "date", kind: .temporal), ColumnInfo(name: "owner", typeName: "objectId", kind: .other),
        ColumnInfo(name: "tags", typeName: "array", kind: .json), ColumnInfo(name: "any", typeName: "int | string", kind: .other),
        ColumnInfo(name: "token", typeName: "uuid", kind: .uuid), ColumnInfo(name: "on", typeName: "bool", kind: .boolean),
    ]

    @Test func previewIsWhatRuns() async throws {
        let set = changes([
            .insertDocument(json: #"{"name": "Ana", "n": {"$numberLong": "5"}, "first name": 1.5}"#),
            .replaceDocument(identity: ["_id": .json(#"{"$oid":"\#(Self.oid)"}"#)], json: #"{"_id": {"$oid": "\#(Self.oid)"}, "at": {"$date": "2024-05-01T00:00:00Z"}}"#),
            .update(identity: ["_id": .text(Self.oid)], values: ["age": .text("31"), "name": .null]),
            .delete(identity: ["_id": .json("7")]),
        ], columns: columns)
        let database = FakeDatabase(role: .primary, collections: ["users": [["_id": .objectID(try #require(MongoObjectID(hex: Self.oid))), "age": 1], ["_id": 7]]])
        let server = try await database.start()
        let session = try await connect(server)
        let preview = try await session.preview(set)
        #expect(preview == [
            #"db.users.insertOne({name: "Ana", n: NumberLong("5"), "first name": 1.5})"#,
            #"db.users.replaceOne({_id: ObjectId("\#(Self.oid)")}, {_id: ObjectId("\#(Self.oid)"), at: ISODate("2024-05-01T00:00:00Z")})"#,
            #"db.users.updateOne({_id: ObjectId("\#(Self.oid)")}, {$set: {age: 31, name: null}})"#,
            "db.users.deleteOne({_id: 7})",
        ])
        #expect(server.commands.isEmpty)

        try await session.apply(set)
        // Reading the preview back gives the same commands.
        let sent = server.commands.dropLast().map { command in
            MongoDocument(command.body.filter { !["lsid", "txnNumber", "autocommit", "startTransaction"].contains($0.key) })
        }
        #expect(sent == (try preview.map { try MongoQueryParser.parse($0).body }))
        #expect(await database.committedTransactions == 1)
        #expect(server.commands.last?.first?.key == "commitTransaction" && server.commands.last?["$db"] == "admin")
        #expect(server.commands.filter { $0["startTransaction"] == true }.count == 1)
        #expect(await database.collections["users"]?.count == 2)
    }

    @Test func valuesTakeTheTypeOfTheField() async throws {
        let database = FakeDatabase()
        let session = try await connect(try await database.start())
        try await session.apply(changes([.insert(values: [
            "_id": .text("1"), "name": .text("12"), "age": .text("5"), "visits": .int(6), "score": .int(2), "price": .text("1.10"),
            "born": .text("2000-01-02T03:04:05Z"), "owner": .text(Self.oid), "tags": .json(#"["x"]"#), "any": .int(1),
            "token": .text("00010203-0405-0607-0809-0a0b0c0d0e0f"), "on": .text("true"), "zz": .bool(true),
        ])], columns: columns.filter { $0.name != "_id" }))
        let stored = try #require(await database.collections["users"]?.first)
        #expect(stored.map(\.key) == ["name", "age", "visits", "score", "price", "born", "owner", "tags", "any", "token", "on", "_id", "zz"])
        #expect(stored["name"] == "12" && stored["age"] == 5 && stored["visits"] == .int64(6) && stored["score"] == .double(2))
        #expect(stored["price"] == MongoDecimal128("1.10").map(MongoValue.decimal128) && stored["born"] == .date(milliseconds: 946_782_245_000))
        #expect(stored["owner"] == MongoObjectID(hex: Self.oid).map(MongoValue.objectID) && stored["tags"] == ["x"] && stored["any"] == 1)
        #expect(stored["token"]?.columnType == "uuid" && stored["on"] == true && stored["_id"] == "1")
    }

    static let invalid: [RowChange] = [
        .insertDocument(json: "[1]"), .insertDocument(json: "{a: }"), .insertDocument(json: #"{"$set": {"a": 1}}"#),
        .replaceDocument(identity: ["_id": .json("1")], json: #"{"$set": {"a": 1}}"#), .replaceDocument(identity: ["_id": .json("1")], json: #"{"_id": 2}"#),
        .replaceDocument(identity: [:], json: "{}"), .delete(identity: ["name": .text("x")]), .delete(identity: ["_id": .json("1"), "x": .int(1)]),
        .update(identity: ["_id": .json("1")], values: ["_id": .int(2)]), .update(identity: ["_id": .json("1")], values: ["a.b": .int(2)]),
        .update(identity: ["_id": .json("1")], values: ["$x": .int(2)]), .update(identity: ["_id": .json("1")], values: [:]),
        .update(identity: ["_id": .json("1")], values: ["age": .text("old")]), .insert(values: ["born": .text("yesterday")]),
        .insert(values: ["a\0b": .int(1)]),
    ]

    /// Nothing is sent when any of the changes is wrong, not even the good ones before it.
    @Test(arguments: invalid.indices) func invalidChanges(_ index: Int) async throws {
        let server = try await FakeDatabase().start()
        let session = try await connect(server)
        let set = changes([.insertDocument(json: "{}"), Self.invalid[index]], columns: columns)
        let kind = await failure { try await session.apply(set) }?.kind
        #expect(kind == .syntax || kind == .unsupported)
        #expect(server.commands.isEmpty)
    }

    @Test func viewsCannotBeEdited() async throws {
        let session = try await connect(try await FakeDatabase().start())
        let set = changes([.insertDocument(json: "{}")], in: ObjectRef(name: "v", kind: .view))
        #expect(await failure { try await session.apply(set) }?.kind == .unsupported)
    }

    // MARK: Atomicity

    private let failing: [RowChange] = [
        .insertDocument(json: #"{"_id": 10}"#), .replaceDocument(identity: ["_id": .json("0")], json: #"{"name": "new"}"#), .delete(identity: ["_id": .json("99")]),
    ]

    @Test func aTransactionUndoesEverything() async throws {
        for role in [FakeDatabase.Role.primary, .mongos] {
            let database = FakeDatabase(role: role, collections: ["users": documents(0..<3)])
            let session = try await connect(try await database.start())
            let error = await failure { try await session.apply(changes(failing)) }
            #expect(error?.kind == .conflict && error?.message.contains("Change 3 of 3") == true && error?.message.contains("Nothing was saved") == true)
            #expect(await database.collections["users"] == documents(0..<3))
            #expect(await database.committedTransactions == 0)
        }
    }

    /// Without transactions the error has to say what stays.
    @Test func withoutTransactionsTheErrorSaysWhatWasSaved() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        let server = try await database.start()
        let session = try await connect(server)
        let error = await failure { try await session.apply(changes(failing)) }
        #expect(error?.kind == .conflict && error?.message.contains("the 2 changes before it were already saved") == true)
        #expect(await database.collections["users"]?.count == 4)
        #expect(!server.commands.contains { $0["lsid"] != nil })

        let duplicate = await failure { try await session.apply(changes([.delete(identity: ["_id": .json("1")]), .insertDocument(json: #"{"_id": 10}"#)])) }
        #expect(duplicate?.kind == .server && duplicate?.message.contains("the change before it was already saved") == true)
    }

    @Test func cancellingATransactionUndoesIt() async throws {
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        await database.override("delete", .ignore)
        let session = try await connect(try await database.start())
        let set = changes([.insertDocument(json: "{}"), .delete(identity: ["_id": .int(1)])])
        let saving = Task { await failure { try await session.apply(set) } }
        try await eventually { await database.collections["users"]?.count == 4 }
        try await Task.sleep(for: .milliseconds(50))
        await session.cancel()
        #expect(await saving.value == .cancelled)
        #expect(await database.committedTransactions == 0)
    }

    /// Some compatible servers look like a replica set but have no transactions.
    @Test func fallsBackWhenTransactionsAreRefused() async throws {
        let database = FakeDatabase(role: .standalone, collections: ["users": documents(0..<3)])
        await database.set(hello: ["setName": "rs0"])
        let session = try await connect(try await database.start())
        try await session.apply(changes([.insertDocument(json: #"{"_id": 10}"#), .delete(identity: ["_id": .json("0")])]))
        #expect(await database.collections["users"]?.map { $0["_id"] } == [1, 2, 10])
        #expect(await database.committedTransactions == 0)
    }

    @Test func aSingleChangeNeedsNoTransaction() async throws {
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        let server = try await database.start()
        let session = try await connect(server)
        try await session.apply(changes([.delete(identity: ["_id": .int(1)])]))
        #expect(await database.collections["users"]?.count == 2 && server.commands.count == 1)
        #expect(await failure { try await session.apply(changes([.delete(identity: ["_id": .int(1)])])) }?.kind == .conflict)
    }

    @Test func aLostCommitIsUnknown() async throws {
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        await database.override("commitTransaction", .hangUp)
        let session = try await connect(try await database.start())
        let set = changes([.insertDocument(json: "{}"), .insertDocument(json: "{}")])
        #expect(await failure { try await session.apply(set) }?.kind == .outcomeUnknown)

        // https://github.com/mongodb/specifications/blob/master/source/transactions/transactions.md#unknowntransactioncommitresult
        await database.override("commitTransaction", .reply(["ok": 0, "code": 64, "errmsg": "timed out", "errorLabels": ["UnknownTransactionCommitResult"]]))
        #expect(await failure { try await session.apply(set) }?.kind == .outcomeUnknown)
    }

    /// The label is up to the client when the server only gives a code.
    @Test(arguments: [11600, 11602, 189, 91, 10107, 13436, 50, 6] as [Int32]) func aCommitCutByAFailoverIsUnknown(_ code: Int32) async throws {
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        await database.override("commitTransaction", .reply(["ok": 0, "code": .int32(code), "errmsg": "stepping down"]))
        let session = try await connect(try await database.start())
        let set = changes([.insertDocument(json: "{}"), .insertDocument(json: "{}")])
        #expect(await failure { try await session.apply(set) } == .outcomeUnknown("The server could not confirm that the changes were saved. stepping down"))

        // These say that nothing was saved.
        await database.override("commitTransaction", .reply(["ok": 0, "code": .int32(code), "errmsg": "undone", "errorLabels": ["TransientTransactionError"]]))
        #expect(await failure { try await session.apply(set) }?.kind != .outcomeUnknown)
        await database.override("commitTransaction", .reply(["ok": 0, "code": 251, "codeName": "NoSuchTransaction", "errmsg": "no such transaction"]))
        #expect(await failure { try await session.apply(set) } == .server(ServerError(message: "no such transaction", code: "NoSuchTransaction")))
    }

    /// The primary has the change, but a new one may not have it.
    @Test func changesWithoutConfirmation() async throws {
        let unconfirmed: MongoValue = ["code": 11602, "codeName": "InterruptedDueToReplStateChange", "errmsg": "operation was interrupted"]
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        await database.override("update", .reply(["ok": 1, "n": 1, "nModified": 1, "writeConcernError": unconfirmed]))
        await database.override("commitTransaction", .reply(["ok": 1, "writeConcernError": unconfirmed]))
        let session = try await connect(try await database.start())
        let update = RowChange.replaceDocument(identity: ["_id": .json("1")], json: "{}"), insert = RowChange.insertDocument(json: "{}")
        #expect(await failure { try await session.apply(changes([update])) } == .outcomeUnknown("The change was saved, but the replica set did not confirm it, "
            + "so a failover could undo it. operation was interrupted (InterruptedDueToReplStateChange)."))
        #expect(await failure { try await session.apply(changes([insert, insert])) } == .outcomeUnknown("The changes were saved, but the replica set did not confirm it, "
            + "so a failover could undo them. operation was interrupted (InterruptedDueToReplStateChange)."))

        // Nothing matched, so there is nothing to confirm.
        await database.override("update", .reply(["ok": 1, "n": 0, "nModified": 0, "writeConcernError": unconfirmed]))
        #expect(await failure { try await session.apply(changes([update])) }?.kind == .conflict)
    }

    @Test func changesInOrderStopWithoutConfirmation() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.override("update", .reply(["ok": 1, "n": 1, "nModified": 1, "writeConcernError": ["code": 64, "errmsg": "waiting for replication timed out"]]))
        let server = try await database.start()
        let session = try await connect(server)
        let update = RowChange.replaceDocument(identity: ["_id": .json("1")], json: "{}"), insert = RowChange.insertDocument(json: "{}")
        let error = await failure { try await session.apply(changes([insert, update, insert])) }
        #expect(error?.kind == .outcomeUnknown && error?.message.contains("Change 2 of 3 was saved, but the replica set did not confirm it") == true)
        #expect(error?.message.contains("the change before it was already saved") == true && error?.message.contains("The changes after it were not sent") == true)
        #expect(server.commands.map { $0.first?.key } == ["insert", "update"])
    }

    /// Whatever stops a transaction, the server undoes it.
    @Test func anInterruptionInTheTransactionIsCertain() async throws {
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        await database.override("delete", .reply(["ok": 1, "n": 0, "writeErrors": [["index": 0, "code": 11602, "errmsg": "operation was interrupted"]]]))
        let session = try await connect(try await database.start())
        #expect(await failure { try await session.apply(changes([.insertDocument(json: "{}"), .delete(identity: ["_id": .int(1)])])) }?.kind == .server)
        #expect(await database.collections["users"]?.count == 3)
    }

    @Test func aConnectionLostInTheTransactionSavesNothing() async throws {
        let database = FakeDatabase(role: .primary, collections: ["users": documents(0..<3)])
        await database.override("delete", .hangUp)
        let session = try await connect(try await database.start())
        let error = await failure { try await session.apply(changes([.insertDocument(json: "{}"), .delete(identity: ["_id": .int(1)])])) }
        #expect(error == .connection("Nothing was saved. The server closed the connection."))
    }

    // MARK: Text

    static let values: [MongoValue] = [
        .double(5), .double(-0.1), .double(.infinity), .double(-.infinity), "a \"quote\" \\ \n é \u{202E}", true, .null, 7, -7, .int64(7), .int64(.min),
        .date(milliseconds: -1), .date(milliseconds: 253_402_300_800_000), .regex(pattern: "a/b\n", options: "im"), .minKey, .maxKey, .undefined,
        .timestamp(seconds: 1, increment: 2), .javascript("f()"), .javascriptWithScope("f()", scope: ["a": .int64(1)]), .symbol("s"), [], [:],
        ["a b": 1, "a.b": 2, "9": 3, "": 4, "$gt": 5, "ñ": 6, "a_1": [1, [2]]],
    ]

    @Test(arguments: values) func mongoshTextReadsBack(_ value: MongoValue) throws {
        #expect(try MongoValue(extendedJSON: MongoshText.value(value)) == value)
    }

    @Test(arguments: ["users", "my users", "a.b", "9lives", "it's \"x\"", "$cmd", "ñandú", "_x"]) func collectionNamesReadBack(_ name: String) throws {
        #expect(try MongoQueryParser.parse("\(MongoshText.collection(name)).find()").collection == name)
    }
}
