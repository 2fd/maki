import DBCore
import DBLanguage
import Testing
@testable import DBMongo

/// Options of the connection string that change what the server does with a command.
@Suite(.timeLimit(.minutes(1)))
struct OptionTests {
    private static let users = ObjectRef(name: "users", kind: .collection)

    // MARK: Concerns

    private static let concerns = ["w": "majority", "journal": "true", "wTimeoutMS": "5000", "readConcernLevel": "majority"]
    private static let write: MongoValue = ["w": "majority", "j": true, "wtimeout": .int64(5000)], read: MongoValue = ["level": "majority"]

    @Test func concernsGoWithEveryCommandThatTakesThem() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server, options: Self.concerns)
        for text in ["db.users.insertOne({_id: 7})", "db.users.updateMany({_id: 7}, {$set: {a: 1}})", "db.users.deleteOne({_id: 7})", "db.users.aggregate([{$match: {}}, {$out: 'copy'}])"] {
            _ = try await session.execute(text, options: ExecuteOptions())
            #expect(server.commands.last?["writeConcern"] == Self.write, "\(text)")
        }
        for text in ["db.users.find()", "db.users.countDocuments({})", "db.users.distinct('name')", "db.users.estimatedDocumentCount()", "db.users.aggregate([])"] {
            _ = try await session.execute(text, options: ExecuteOptions())
            #expect(server.commands.last?["readConcern"] == Self.read && server.commands.last?["writeConcern"] == nil, "\(text)")
        }
        _ = try await session.execute("show collections; db.users.getIndexes(); db.users.find().explain()", options: ExecuteOptions())
        #expect(server.commands.suffix(3).allSatisfy { $0["readConcern"] == nil && $0["writeConcern"] == nil })
        try await session.apply(ChangeSet(object: Self.users, columns: [], changes: [.delete(identity: ["_id": .json("1")])]))
        #expect(server.commands.last?["writeConcern"] == Self.write)
    }

    @Test func theCommandWins() async throws {
        let server = try await FakeDatabase(collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server, options: Self.concerns)
        _ = try await session.execute("db.runCommand({insert: 'users', documents: [{_id: 9}], writeConcern: {w: 1}})", options: ExecuteOptions())
        #expect(server.commands.last?["writeConcern"] == ["w": 1])
        _ = try await session.execute("db.runCommand({find: 'users', readConcern: {level: 'local'}})", options: ExecuteOptions())
        #expect(server.commands.last?["readConcern"] == ["level": "local"])
    }

    /// In a transaction, the server only takes a write concern with the commit.
    @Test func transactions() async throws {
        let server = try await FakeDatabase(role: .primary, collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server, options: Self.concerns)
        try await session.apply(ChangeSet(object: Self.users, columns: [], changes: [.insertDocument(json: "{}"), .delete(identity: ["_id": .json("1")])]))
        #expect(server.commands.map { $0.first?.key } == ["insert", "delete", "commitTransaction"])
        #expect(server.commands.map { $0["writeConcern"] } == [nil, nil, Self.write])
        #expect(server.commands.allSatisfy { $0["readConcern"] == nil })
    }

    static let writeConcerns: [([String: String], MongoValue?)] = [
        ([:], nil), (["w": "2"], ["w": 2]), (["W": "dc-east"], ["w": "dc-east"]), (["journal": "FALSE"], ["j": false]), (["wTimeoutMS": "0"], nil),
        // Changes need an answer, so the server keeps its default.
        (["w": "0"], nil),
    ]
    @Test(arguments: writeConcerns.indices) func writeConcern(_ index: Int) throws {
        let (options, expected) = Self.writeConcerns[index]
        var command: MongoDocument = ["insert": "users", "documents": []]
        try MongoOptions(.mongo(options: options)).concerns.complete(&command)
        #expect(command["writeConcern"] == expected)
    }

    @Test(arguments: [["w": "-1"], ["w": "99999999999"], ["journal": "yes"], ["wTimeoutMS": "-1"], ["wTimeoutMS": "soon"]])
    func invalidConcerns(_ options: [String: String]) {
        #expect(throws: DBError.self) { try MongoOptions(.mongo(options: options)) }
    }

    // MARK: Read preference

    private static let analytics = ["readPreference": "secondary", "readPreferenceTags": "nodeType:ANALYTICS"]

    /// A router sends reads where the preference says, also when the session can write.
    @Test(arguments: [true, false]) func routersGetThePreference(readOnly: Bool) async throws {
        let server = try await FakeDatabase(role: .mongos, collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server, purpose: .interactive(readOnly: readOnly), options: Self.analytics)
        let preference: MongoValue = ["mode": "secondary", "tags": [["nodeType": "ANALYTICS"]]]
        let result = try await session.execute("db.users.find()", options: ExecuteOptions()).first
        #expect(server.commands.last?["$readPreference"] == preference && result?.notices.isEmpty == true)
        _ = try await session.browse(BrowseRequest(object: Self.users))
        #expect(server.commands.last?["$readPreference"] == preference)
        _ = try await session.count(Self.users, filter: .raw("{a: 1}"))
        #expect(server.commands.last?["$readPreference"] == preference)
    }

    @Test func writesThroughARouterHaveNoPreference() async throws {
        let server = try await FakeDatabase(role: .mongos, collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server, options: Self.analytics)
        _ = try await session.execute("db.users.insertOne({_id: 7})", options: ExecuteOptions())
        _ = try await session.execute("db.users.aggregate([{$out: 'copy'}])", options: ExecuteOptions())
        try await session.apply(ChangeSet(object: Self.users, columns: [], changes: [.insertDocument(json: "{}"), .delete(identity: ["_id": .json("1")])]))
        #expect(server.commands.count == 5 && server.commands.allSatisfy { $0["$readPreference"] == nil })
    }

    /// One connection serves reads and writes, so on a replica set it is the one to the primary. The user has to know.
    @Test func thePrimarySaysThatItIsNotASecondary() async throws {
        let server = try await FakeDatabase(role: .primary, collections: ["users": documents(0..<3)]).start()
        let session = try await connect(server, options: Self.analytics)
        let results = try await session.execute("db.users.insertOne({_id: 9}); db.users.find(); db.users.find()", options: ExecuteOptions())
        #expect(results.map(\.notices.count) == [0, 1, 0])
        #expect(results[1].notices.first?.contains("readPreference=secondary") == true && results[1].notices.first?.contains("Read-only") == true)
        #expect(try await session.browse(BrowseRequest(object: Self.users)).notices.count == 1)

        for (readOnly, options) in [(true, Self.analytics), (false, [:]), (false, ["readPreference": "primaryPreferred"]), (false, ["readPreference": "secondary", "directConnection": "true"])] {
            let session = try await connect(server, purpose: .interactive(readOnly: readOnly), options: options)
            #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.notices.isEmpty == true)
        }
    }
}
