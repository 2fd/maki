import DBCore
import DBLanguage
import Testing
@testable import DBMongo

/// Second layer of RO-6: nothing here may reach the server, whatever `DBPolicy` decided.
struct ReadOnlyTests {
    static let refused = [
        "db.users.insertOne({a: 1})", "db.users.updateOne({}, {$set: {a: 1}})", "db.users.deleteMany({})", "db.users.replaceOne({}, {a: 1})",
        "{drop: 'users'}", "{dropDatabase: 1}", "{findAndModify: 'users', query: {}, remove: true}", "{mapReduce: 'users', map: 'x', reduce: 'y', out: 'z'}",
        "{create: 'x'}", "{eval: 'db.x.drop()'}", "{killOp: 1, op: 5}", "{shutdown: 1}", "{getMore: NumberLong(1), collection: 'users'}",
        "{validate: 'users'}", "{setParameter: 1, x: 1}", "{Find: 'users'}", "{createIndexes: 'users', indexes: []}", "{insert: 'users', documents: [{}]}",
        "db.users.aggregate([{$out: 'x'}])", "db.users.aggregate([{$merge: {into: 'x'}}])", "db.users.find({$where: 'sleep(1000)'})",
        "db.users.find({$or: [{a: 1}, {b: {$not: {$where: '1'}}}]})", "db.users.find({$expr: {$function: {body: 'f', args: [], lang: 'js'}}})",
        "db.users.aggregate([{$group: {_id: 1, x: {$accumulator: {}}}}])", "db.users.aggregate([{$lookup: {from: 'a', pipeline: [{$out: 'x'}], as: 'b'}}])",
        "db.users.aggregate([{$facet: {a: [{$unionWith: {coll: 'b', pipeline: [{$merge: 'c'}]}}]}}])", "db.users.countDocuments({$where: '1'})",
        "db.users.distinct('a', {$where: '1'})", "db.users.find({}, {a: {$function: {}}})", "db.users.aggregate([{$out: 'x'}]).explain()",
        "{usersInfo: 1, showCredentials: true}", "{usersInfo: 'ana'}", "{usersInfo: {forAllDBs: true}}", "{rolesInfo: 1, showPrivileges: true}", "{createUser: 'ana'}",
        "{explain: {update: 'users', updates: []}}", "{explain: {delete: 'users', deletes: []}}", "{explain: 'users'}", "{explain: {explain: {find: 'a'}}}",
    ]

    @Test func refusals() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        let server = try await database.start()
        for purpose in [SessionPurpose.agent(readOnly: true), .interactive(readOnly: true)] {
            let session = try await connect(server, purpose: purpose)
            for text in Self.refused {
                #expect(await failure { try await session.execute(text, options: ExecuteOptions()) }?.kind == .unsupported, "\(text)")
            }
            #expect(await failure { try await session.execute("db.users.find(); db.users.find()", options: ExecuteOptions()) }?.kind == .syntax)
            #expect(await failure { try await session.browse(BrowseRequest(object: ObjectRef(name: "users"), filter: .raw("{$where: '1'}"))) }?.kind == .unsupported)
            #expect(await failure { try await session.count(ObjectRef(name: "users"), filter: .raw("{$where: '1'}")) }?.kind == .unsupported)
            let change = ChangeSet(object: ObjectRef(name: "users", kind: .collection), columns: [], changes: [.insertDocument(json: "{}")])
            #expect(await failure { try await session.apply(change) }?.kind == .unsupported)
        }
        #expect(server.commands.isEmpty)
        #expect(await database.collections["users"]?.count == 3)
    }

    @Test(arguments: [
        "db.users.find({a: {$gt: 1}})", "db.users.aggregate([{$match: {}}])", "db.users.countDocuments({})", "db.users.distinct('name')", "show collections",
        "show dbs", "db.users.getIndexes()", "db.users.find().explain()", "{ping: 1}", "{buildInfo: 1}", "db.users.find({note: '$where and $out are only text'})",
    ])
    func allowed(_ text: String) async throws {
        let session = try await connect(try await FakeDatabase(collections: ["users": documents(0..<3)]).start(), purpose: .agent(readOnly: true))
        _ = try await session.execute(text, options: ExecuteOptions(rowLimit: 10))
    }

    @Test func theAppCanReadToo() async throws {
        let session = try await connect(try await FakeDatabase(collections: ["users": documents(0..<3)]).start(), purpose: .agent(readOnly: true))
        #expect(try await session.listObjects(schema: nil).count == 1)
        #expect(try await session.describe(ObjectRef(name: "users")).columns.count == 2)
        #expect(try await session.browse(BrowseRequest(object: ObjectRef(name: "users"))).rows.count == 3)
        try await session.ping()
    }
}
