import DBCore
import DBDemo
import Foundation
import Testing

@Suite("Demo SQL: changes")
struct SQLChangeTests {
    private func changes(_ session: any DatabaseSession, _ name: String, _ changes: [RowChange]) async throws -> ChangeSet {
        let object = table(name, session.engine)
        return ChangeSet(object: object, columns: try await session.describe(object).columns, changes: changes)
    }

    private func apply(_ session: any DatabaseSession, _ name: String, _ list: RowChange...) async -> DBError? {
        await failure { try await session.apply(try await changes(session, name, list)) }
    }

    private func row(_ session: any DatabaseSession, _ name: String, id: Int) async throws -> [String: DBValue]? {
        let filter = RowFilter.conditions([FilterCondition(column: "id", value: String(id))], matchAll: true)
        let result = try await session.browse(BrowseRequest(object: table(name, session.engine), filter: filter))
        return result.rows.first.map { Dictionary(uniqueKeysWithValues: zip(result.columns.map(\.name), $0)) }
    }

    private func count(_ session: any DatabaseSession, _ name: String) async throws -> Int {
        try await session.count(table(name, session.engine), filter: .none).value
    }

    @Test(arguments: [Engine.postgres, .mysql])
    func updatesInsertsAndDeletes(engine: Engine) async throws {
        let session = try await open(engine)
        let before = try await count(session, "users")
        let error = await apply(session, "users",
                                .update(identity: ["id": .int(3)], values: ["full_name": .text("Renamed"), "preferences": .null, "is_active": .text("false")]),
                                .insert(values: ["email": .text("ada@example.com"), "full_name": .text("Ada")]))
        #expect(error == nil)
        let renamed = try #require(try await row(session, "users", id: 3))
        #expect(renamed["full_name"] == .text("Renamed") && renamed["preferences"] == .null && renamed["is_active"] == .bool(false))
        let added = try #require(try await row(session, "users", id: before + 1))
        #expect(added["email"] == .text("ada@example.com") && added["role"] == .text("customer") && added["last_login_at"] == .null)
        #expect(added["public_id"]?.displayText?.count == 36 && added["created_at"]?.displayText?.hasPrefix("2026-12-18 18:00:00") == true)

        #expect(await apply(session, "users", .delete(identity: ["id": .int(Int64(before + 1))])) == nil)
        #expect(try await count(session, "users") == before)
    }

    @Test func everythingRollsBackOnConflict() async throws {
        let session = try await open(.postgres)
        let before = try #require(try await row(session, "users", id: 3))
        let error = await apply(session, "users", .update(identity: ["id": .int(3)], values: ["full_name": .text("Renamed")]),
                                .update(identity: ["id": .int(99_999)], values: ["full_name": .text("Nobody")]))
        #expect(error?.isConflict == true)
        #expect(try await row(session, "users", id: 3) == before)
        // More than one row is a conflict too.
        #expect(await apply(session, "users", .update(identity: ["role": .text("customer")], values: ["full_name": .text("All")]))?.isConflict == true)
        #expect(await apply(session, "users", .delete(identity: ["id": .int(99_999)]))?.isConflict == true)
        #expect(await apply(session, "users", .delete(identity: [:]))?.isUnsupported == true)
    }

    @Test func checksConstraints() async throws {
        let postgres = try await open(.postgres), mysql = try await open(.mysql)
        let email = try #require(try await row(postgres, "users", id: 1)?["email"])
        let duplicate = RowChange.insert(values: ["email": email, "full_name": .text("Copy")])
        #expect(serverCode(await apply(postgres, "users", duplicate)) == "23505")
        #expect(serverCode(await apply(mysql, "users", duplicate)) == "1062")
        #expect(serverCode(await apply(postgres, "users", .insert(values: ["email": .text("x@example.com")]))) == "23502")
        #expect(serverCode(await apply(postgres, "users", .update(identity: ["id": .int(1)], values: ["email": .null]))) == "23502")
        #expect(serverCode(await apply(postgres, "order_items", .update(identity: ["order_id": .int(1), "line": .int(1)], values: ["product_id": .int(9_999)]))) == "23503")
        // Saving the same value again is not a duplicate.
        #expect(await apply(postgres, "users", .update(identity: ["id": .int(1)], values: ["email": email])) == nil)
    }

    @Test func foreignKeysRestrictOrCascade() async throws {
        let session = try await open(.postgres)
        let owner = try #require(try await row(session, "orders", id: 10)?["user_id"])
        #expect(serverCode(await apply(session, "users", .delete(identity: ["id": owner]))) == "23503")
        #expect(serverCode(await apply(session, "users", .update(identity: ["id": owner], values: ["id": .int(5_000)]))) == "23503")

        let (orders, items) = (try await count(session, "orders"), try await count(session, "order_items"))
        let lines = try await session.count(table("order_items"), filter: .conditions([FilterCondition(column: "order_id", value: "10")], matchAll: true)).value
        #expect(lines > 0)
        #expect(await apply(session, "orders", .delete(identity: ["id": .int(10)])) == nil)
        #expect(try await count(session, "orders") == orders - 1)
        #expect(try await count(session, "order_items") == items - lines)
    }

    @Test func viewsFollowTheTablesAndAreNotEditable() async throws {
        let session = try await open(.postgres), view = ObjectRef(schema: "public", name: "order_summaries", kind: .view)
        let filter = RowFilter.conditions([FilterCondition(column: "order_id", value: "10")], matchAll: true)
        #expect(await apply(session, "orders", .update(identity: ["id": .int(10)], values: ["status": .text("refunded")])) == nil)
        #expect(try await session.browse(BrowseRequest(object: view, filter: filter)).texts("status") == ["refunded"])
        let columns = try await session.describe(view).columns
        let change = ChangeSet(object: view, columns: columns, changes: [.delete(identity: ["order_id": .int(10)])])
        #expect(await failure { try await session.apply(change) }?.isUnsupported == true)
    }

    @Test func previewShowsTheStatementsAndChangesNothing() async throws {
        let session = try await open(.postgres), before = try await count(session, "users")
        let statements = try await session.preview(try await changes(session, "users", [.delete(identity: ["id": .int(140)])]))
        #expect(statements == [#"DELETE FROM "public"."users" WHERE "id" = 140"#])
        #expect(try await count(session, "users") == before)
    }

    @Test func readOnlySessionsRefuseChanges() async throws {
        let session = try await open(.postgres, readOnly: true)
        #expect(serverCode(await apply(session, "users", .delete(identity: ["id": .int(140)]))) == "25006")
    }
}
