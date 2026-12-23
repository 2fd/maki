import DBCore
import DBDemo
import Foundation
import Testing

@Suite("Demo MongoDB", .timeLimit(.minutes(1)))
struct MongoTests {
    private let customers = ObjectRef(name: "customers", kind: .collection)

    private func count(_ session: any DatabaseSession, _ filter: String) async throws -> Int {
        try await session.count(customers, filter: .raw(filter)).value
    }

    private func apply(_ session: any DatabaseSession, _ changes: RowChange...) async -> DBError? {
        await failure { try await session.apply(ChangeSet(object: customers, columns: [], changes: changes)) }
    }

    @Test func documentsComeWithTheirText() async throws {
        let session = try await open(.mongodb)
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["customers", "reviews"])
        #expect(try await session.listSchemas().isEmpty)
        let result = try await session.browse(BrowseRequest(object: customers, limit: 50))
        #expect(result.rows.count == 50 && result.documents?.count == 50)
        #expect(result.columns.first == ResultColumn(name: "_id", typeName: "objectId", kind: .other))
        #expect(Set(result.columns.map(\.typeName)).isSuperset(of: ["string", "int", "object", "array", "decimal", "date"]))
        for document in result.documents ?? [] { #expect(throws: Never.self) { try JSONSerialization.jsonObject(with: Data(document.utf8)) } }
        let structure = try await session.describe(customers)
        #expect(structure.identityColumns == ["_id"] && structure.indexes.contains { $0.name == "email_1" && $0.isUnique })
        #expect(serverCode(await failure { _ = try await session.describe(ObjectRef(name: "nope", kind: .collection)) }) == "NamespaceNotFound")
        #expect(try await session.browse(BrowseRequest(object: ObjectRef(name: "nope", kind: .collection))).rows.isEmpty)
    }

    @Test func findFilters() async throws {
        let session = try await open(.mongodb), all = try await count(session, "")
        let active = try await count(session, "{status: 'active'}")
        #expect(active > 0 && active < all)
        #expect(try await count(session, #"{"status": {"$ne": "active"}}"#) == all - active)
        #expect(try await count(session, "{status: {$in: ['active', 'paused', 'closed']}}") == all)
        #expect(try await count(session, "{$or: [{status: 'active'}, {status: {$ne: 'active'}}]}") == all)
        #expect(try await count(session, "{$and: [{status: 'active'}, {status: 'closed'}]}") == 0)
        let adults = try await count(session, "{age: {$gte: 30, $lt: 40}}")
        let ages = try await session.browse(BrowseRequest(object: customers, filter: .raw("{age: {$gte: 30, $lt: 40}}"))).texts("age").compactMap { Int($0) }
        #expect(adults > 0 && ages.count == adults && ages.allSatisfy { (30..<40).contains($0) })
        #expect(try await count(session, "{'address.city': 'Lisbon'}") > 0)
        #expect(try await count(session, "{tags: 'vip'}") > 0)
        #expect(try await count(session, "{balance: {$gt: 100}}") > 0)
        #expect(try await count(session, "{createdAt: {$gt: {$date: '2026-06-01T00:00:00Z'}}}") > 0)
        // `null` also matches a missing field.
        let missing = try await count(session, "{referredBy: {$exists: false}}")
        #expect(try await count(session, "{referredBy: null}") > missing && missing > 0)
        #expect(await failure { _ = try await count(session, "{status: ") }?.isSyntax == true)
        #expect(await failure { _ = try await count(session, "[1]") }?.isSyntax == true)
        #expect(serverCode(await failure { _ = try await count(session, "{$where: 'true'}") }) == "BadValue")
        #expect(serverCode(await failure { _ = try await count(session, "{age: {$regex: 'a'}}") }) == "BadValue")
        #expect(await failure { _ = try await count(session, String(repeating: "[", count: 60_000)) } != nil)
        // Deep nesting must not overflow the stack.
        func nested(_ levels: Int) -> String { String(repeating: "[", count: levels) + String(repeating: "]", count: levels) }
        #expect(try await count(session, "{tags: \(nested(99))}") == 0)
        #expect(await failure { _ = try await count(session, "{tags: \(nested(100))}") }?.isSyntax == true)
        #expect(await failure { _ = try await count(session, "{tags: \(nested(500))}") }?.isSyntax == true)
        #expect(await apply(session, .insertDocument(json: "{\"deep\": \(nested(99))}")) == nil)
        #expect(try await session.browse(BrowseRequest(object: customers, limit: 1_000)).texts("deep") == [nested(99)])
    }

    @Test func conditionsAndSort() async throws {
        let session = try await open(.mongodb)
        let older = RowFilter.conditions([FilterCondition(column: "age", op: .greaterThan, value: "60")], matchAll: true)
        let result = try await session.browse(BrowseRequest(object: customers, filter: older, sort: [SortOrder(column: "age", ascending: false)]))
        let ages = try result.texts("age").compactMap { Int($0) }
        #expect(!ages.isEmpty && ages.allSatisfy { $0 > 60 } && ages == ages.sorted(by: >))
        // Rows and documents stay together.
        #expect(zip(ages, result.documents ?? []).allSatisfy { $1.contains("\"age\": \($0)") })
        #expect(try await session.browse(BrowseRequest(object: customers, sort: [SortOrder(column: "referredBy")])).values("referredBy").first == .null)
    }

    @Test func editsDocuments() async throws {
        let session = try await open(.mongodb), all = try await count(session, "")
        let id = try #require(try await session.browse(BrowseRequest(object: customers, limit: 1)).texts("_id").first)
        let identity = ["_id": DBValue.json(#"{"$oid": "\#(id)"}"#)]
        #expect(await apply(session, .replaceDocument(identity: identity, json: #"{"name": "Replaced", "zeta": 1}"#), .insertDocument(json: "{}"),
                            .insertDocument(json: #"{"_id": 7, "name": "Seven"}"#)) == nil)
        #expect(try await count(session, "") == all + 2)
        let replaced = try await session.browse(BrowseRequest(object: customers, filter: .raw("{name: 'Replaced'}")))
        #expect(try replaced.texts("_id") == [id] && replaced.texts("zeta") == ["1"])
        // The cell of the grid identifies the document too.
        #expect(await apply(session, .delete(identity: ["_id": .text(id)]), .delete(identity: ["_id": .int(7)])) == nil)
        #expect(try await count(session, "") == all)
    }

    @Test func failedChangesLeaveNoTrace() async throws {
        let session = try await open(.mongodb), all = try await count(session, "")
        let insert = RowChange.insertDocument(json: #"{"_id": 1}"#)
        #expect(serverCode(await apply(session, insert, insert)) == "DuplicateKey")
        #expect(await apply(session, insert, .delete(identity: ["_id": .text("nobody")]))?.isConflict == true)
        #expect(await apply(session, insert, .insertDocument(json: "{broken"))?.isSyntax == true)
        #expect(await apply(session, .insertDocument(json: "[1]"))?.isSyntax == true)
        #expect(await apply(session, .delete(identity: [:]))?.isUnsupported == true)
        #expect(await apply(session, .update(identity: ["_id": .int(1)], values: ["a": .int(1)]))?.isUnsupported == true)
        let id = try #require(try await session.browse(BrowseRequest(object: customers, limit: 1)).texts("_id").first)
        #expect(serverCode(await apply(session, .replaceDocument(identity: ["_id": .text(id)], json: #"{"_id": 5}"#))) == "ImmutableField")
        #expect(try await count(session, "") == all)
        let readOnly = try await open(.mongodb, readOnly: true)
        #expect(await apply(readOnly, insert)?.isUnsupported == true)
    }

    @Test func preview() async throws {
        let changes = ChangeSet(object: customers, columns: [], changes: [.insertDocument(json: #"{"a": 1}"#), .delete(identity: ["_id": .int(4)])])
        #expect(try await open(.mongodb).preview(changes) == [#"db.customers.insertOne({"a": 1})"#, "db.customers.deleteOne({_id: 4})"])
    }

    @Test func shell() async throws {
        let session = try await open(.mongodb)
        func run(_ text: String) async throws -> ResultSet { try #require(try await session.execute(text, options: ExecuteOptions(rowLimit: 100)).first) }
        let found = try await run("db.customers.find({age: {$gt: 21}}).sort({age: -1}).limit(10);")
        let ages = try found.texts("age").compactMap { Int($0) }
        #expect(ages.count == 10 && ages == ages.sorted(by: >) && found.notices.isEmpty && found.documents?.count == 10)
        let whole = try await run("db.customers.find()")
        #expect(whole.rows.count == 100 && whole.documents?.count == 100 && whole.isTruncated)
        #expect(try await run("db.customers.countDocuments({status: 'active'})").rows == [[.int(Int64(try await count(session, "{status: 'active'}")))]])
        #expect(try await !run("db.reviews.aggregate([{$group: {_id: '$product'}}])").notices.isEmpty)
        #expect(try await run("db.customers.deleteMany({})").affectedRows == 1)
        #expect(try await count(session, "") == 120)
        let hostile = "db.customers.find(" + String(repeating: ").sort(", count: 8_000)
        #expect(try await !run(hostile).notices.isEmpty)
        #expect(try await session.execute("  ", options: ExecuteOptions()).isEmpty)
        let readOnly = try await open(.mongodb, readOnly: true)
        #expect(await failure { _ = try await readOnly.execute("db.customers.deleteMany({})", options: ExecuteOptions()) }?.isUnsupported == true)
    }
}
