import DBCore
import DBLanguage
import Testing
@testable import DBMongo

/// Lists and structures when the server is slow, the user has few privileges, or a collection is not like the others.
@Suite(.timeLimit(.minutes(1)))
struct StructureTests {
    private func reference(_ name: String) -> ObjectRef { ObjectRef(name: name, kind: .collection) }

    private static let metrics: [MongoDocument] = (0..<100).map { ["at": .date(milliseconds: Int64($0) * 1000), "sensor": "s1", "_id": .objectID(.generate()), "value": 1] }

    // MARK: Estimates

    /// The server would read every measurement to count them.
    @Test func timeSeriesAreNotCounted() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.addTimeSeries("metrics", Self.metrics)
        await database.override("count", on: "metrics", .ignore)
        let server = try await database.start()
        let objects = try await connect(server).listObjects(schema: nil)
        #expect(objects == [ObjectInfo(ref: reference("metrics")), ObjectInfo(ref: reference("users"), estimatedRows: 3)])
        #expect(server.commands.filter { $0["count"] != nil }.map { $0["count"] } == ["users"])
    }

    @Test func aSlowCountOnlyLosesItsEstimate() async throws {
        let database = FakeDatabase(collections: ["a": documents(0..<1), "b": documents(0..<2), "c": documents(0..<3)])
        await database.override("count", on: "b", .reply(["ok": 0, "code": 50, "codeName": "MaxTimeMSExpired", "errmsg": "operation exceeded time limit"]))
        let server = try await database.start()
        let session = try await connect(server)
        #expect(try await session.listObjects(schema: nil).map(\.estimatedRows) == [1, nil, 3])
        let limits = server.commands.filter { $0["count"] != nil }.map { $0["maxTimeMS"]?.integerValue ?? 0 }
        #expect(limits.count == 3 && limits.allSatisfy { (1...1500).contains($0) })

        // A server that does not know the limit.
        await database.override("count", on: "b", .ignore)
        let start = ContinuousClock.now
        #expect(try await session.listObjects(schema: nil).map(\.estimatedRows) == [1, nil, nil])
        #expect(start.duration(to: .now) < .seconds(5))
        try await session.ping()
    }

    // MARK: Structure

    @Test func timeSeriesHaveNoIdentity() async throws {
        let database = FakeDatabase()
        await database.addTimeSeries("metrics", Self.metrics)
        await database.set(indexes: [["v": 2, "key": ["sensor": 1, "at": 1], "name": "sensor_1_at_1"]], of: "metrics")
        let server = try await database.start()
        let structure = try await connect(server).describe(reference("metrics"))
        #expect(structure.ref == reference("metrics"))
        #expect(structure.columns.map(\.name) == ["at", "sensor", "_id", "value"] && structure.identityColumns.isEmpty)
        #expect(structure.indexes.map(\.name) == ["sensor_1_at_1"])
        #expect(structure.ddl?.hasPrefix(#"db.createCollection("metrics", {timeseries: {timeField: "at", metaField: "sensor"}})"#) == true)
        #expect(server.commands.filter { $0["find"] != nil }.map { $0["sort"] } == [nil])
    }

    /// The first documents are enough, whether the server applies the limit or not.
    @Test(arguments: [true, false]) func aSlowSampleOfTheNewestDocuments(appliesTheLimit: Bool) async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<300)])
        let server = try await FakeServer { request in
            guard request.name == "find", request.command["sort"] != nil else { return await database.handle(request) }
            return appliesTheLimit ? .reply(["ok": 0, "code": 50, "codeName": "MaxTimeMSExpired", "errmsg": "operation exceeded time limit"]) : .ignore
        }
        let session = try await connect(server)
        let start = ContinuousClock.now
        let structure = try await session.describe(reference("users"))
        #expect(structure.columns.map(\.name) == ["_id", "name"] && structure.identityColumns == ["_id"] && structure.indexes.count == 1)
        #expect(start.duration(to: .now) < .seconds(6))
        #expect((1...2000).contains(server.commands.last { $0["sort"] != nil }?["maxTimeMS"]?.integerValue ?? 0))
        try await session.ping()
    }

    // MARK: Privileges

    /// A role with `find` and `update` on the collection, and nothing on the database.
    @Test func privilegesOnCollectionsOnly() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.addView("active", documents(0..<1))
        await database.set(hasDatabasePrivileges: false)
        let session = try await connect(try await database.start())
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["active", "users"])

        let users = try await session.describe(reference("users"))
        #expect(users.ref == reference("users") && users.columns.map(\.name) == ["_id", "name"] && users.identityColumns == ["_id"] && users.indexes.isEmpty)
        #expect(users.ddl == """
            // This user has no permission to read the options of the collection.
            db.createCollection("users")
            // This user has no permission to read the indexes.
            """)
        try await session.apply(ChangeSet(object: users.ref, columns: users.columns, changes: [.delete(identity: ["_id": .json("1")])]))

        let active = try await session.describe(ObjectRef(name: "active", kind: .view))
        #expect(active.ref.kind == .view && active.ddl == "// This user has no permission to read the definition of the view.")
        // It may exist: the server did not say.
        #expect(await failure { try await session.describe(reference("nope")) } == .server(ServerError(message: "not authorized on shop to execute command", code: "Unauthorized")))
    }

    /// Small Atlas clusters refuse with their own code. Other errors are still errors.
    @Test func refusedIndexes() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.override("listIndexes", .reply(["ok": 0, "code": 8000, "codeName": "AtlasError", "errmsg": "user is not allowed to do action [listIndexes] on [shop.users]"]))
        let session = try await connect(try await database.start())
        let users = try await session.describe(reference("users"))
        #expect(users.indexes.isEmpty && users.ddl?.contains("no permission to read the indexes") == true && users.ddl?.contains("options") == false)
        await database.override("listIndexes", .reply(["ok": 0, "code": 1, "codeName": "InternalError", "errmsg": "broken"]))
        #expect(await failure { try await session.describe(reference("users")) }?.kind == .server)
    }
}
