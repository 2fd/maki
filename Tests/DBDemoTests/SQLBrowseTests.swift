import DBCore
import DBDemo
import Foundation
import Testing

private func filter(_ column: String, _ op: FilterOperator, _ value: String = "") -> RowFilter {
    .conditions([FilterCondition(column: column, op: op, value: value)], matchAll: true)
}

private func browse(_ name: String, _ filter: RowFilter = .none, sort: [DBCore.SortOrder] = [], engine: Engine = .postgres) async throws -> ResultSet {
    try await open(engine).browse(BrowseRequest(object: table(name, engine), filter: filter, sort: sort, limit: 10_000))
}

private func numbers(_ texts: [String]) -> [Double] { texts.compactMap(Double.init) }

@Suite("Demo SQL: browsing")
struct SQLBrowseTests {
    @Test(arguments: [Engine.postgres, .mysql])
    func tablesHaveRowsOfEveryKind(engine: Engine) async throws {
        let session = try await open(engine)
        let objects = try await session.listObjects(schema: engine == .postgres ? "public" : nil)
        #expect(objects.map(\.ref.name) == ["order_items", "order_summaries", "orders", "products", "users"])
        var kinds: Set<ValueKind> = [], hasNull = false
        for object in objects {
            let result = try await session.browse(BrowseRequest(object: object.ref, limit: 10_000))
            #expect(result.rows.count >= 50)
            #expect(result.rows.allSatisfy { $0.count == result.columns.count })
            #expect(try await session.count(object.ref, filter: .none) == RowCount(value: result.rows.count, isEstimate: false))
            if let estimate = object.estimatedRows { #expect(estimate == result.rows.count) }
            kinds.formUnion(result.columns.map(\.kind))
            hasNull = hasNull || result.rows.contains { $0.contains(.null) }
        }
        #expect(kinds.isSuperset(of: [.text, .integer, .decimal, .boolean, .temporal, .json, .binary, .uuid, .enumeration]))
        #expect(hasNull)
    }

    @Test func valuesAreConsistent() async throws {
        let orders = try await browse("orders"), items = try await browse("order_items")
        var totals: [String: Decimal] = [:]
        for row in items.rows {
            let numbers = row.map { Decimal(string: $0.displayText ?? "0") ?? 0 }
            totals[row[0].displayText ?? "", default: 0] += numbers[3] * numbers[4] - numbers[5]
        }
        for (id, total) in zip(try orders.texts("id"), try orders.texts("total")) { #expect(totals[id] == Decimal(string: total)) }

        for address in try orders.texts("shipping_address") { #expect(throws: Never.self) { try JSONSerialization.jsonObject(with: Data(address.utf8)) } }
        // The grid must tell NULL from empty text.
        #expect(try orders.values("notes").contains(.null) && orders.values("notes").contains(.text("")))
        #expect(try orders.texts("placed_at").allSatisfy { $0.wholeMatch(of: /\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\+00/) != nil })
        #expect(try await browse("orders", engine: .mysql).texts("placed_at").allSatisfy { $0.count == 19 })
        #expect(try await browse("users").texts("email").allSatisfy { $0.hasSuffix("@example.com") })
    }

    @Test func comparesNumbersAsNumbers() async throws {
        let all = numbers(try await browse("orders").texts("total"))
        for (op, matches) in [(FilterOperator.greaterThan, { $0 > 99.5 }), (.greaterOrEqual, { $0 >= 99.5 }), (.lessThan, { $0 < 99.5 }),
                              (.lessOrEqual, { $0 <= 99.5 })] as [(FilterOperator, (Double) -> Bool)] {
            let found = numbers(try await browse("orders", filter("total", op, "99.5")).texts("total"))
            #expect(found == all.filter(matches))
            #expect(!found.isEmpty && found.count < all.count)
        }
        #expect(try await browse("orders", filter("id", .equals, " 7.0 ")).texts("id") == ["7"])
        #expect(try await browse("orders", filter("id", .notEquals, "7")).rows.count == all.count - 1)
        #expect(try await browse("orders", filter("id", .inList, "3, '5',9000")).texts("id") == ["3", "5"])
    }

    @Test func comparesTextDatesAndFlags() async throws {
        #expect(try await browse("users", filter("full_name", .contains, "GARCÍA")).texts("full_name").allSatisfy { $0.contains("García") })
        #expect(try await !browse("users", filter("full_name", .contains, "GARCÍA")).rows.isEmpty)
        #expect(try await browse("users", filter("email", .startsWith, "olivia.")).texts("email").allSatisfy { $0.hasPrefix("olivia.") })
        #expect(try await browse("products", filter("name", .endsWith, "sand")).texts("name").allSatisfy { $0.hasSuffix("Sand") })
        // LIKE wildcards have no meaning in the value.
        #expect(try await browse("users", filter("email", .contains, "%")).rows.isEmpty)

        let recent = try await browse("orders", filter("placed_at", .greaterOrEqual, "2026-12-01T00:00:00Z")).texts("placed_at")
        #expect(!recent.isEmpty && recent.allSatisfy { $0 >= "2026-12-01" })
        let inactive = try await browse("users", filter("is_active", .equals, "no"))
        #expect(try !inactive.rows.isEmpty && inactive.values("is_active").allSatisfy { $0 == .bool(false) })
        let someID = try #require(try await browse("users").texts("public_id").first)
        #expect(try await browse("users", filter("public_id", .equals, someID.uppercased())).rows.count == 1)
    }

    @Test func nullMatchesOnlyIsNull() async throws {
        let total = try await browse("orders").rows.count
        let null = try await browse("orders", filter("notes", .isNull)).rows.count
        let empty = try await browse("orders", filter("notes", .equals, "")).rows.count
        #expect(try await browse("orders", filter("notes", .isNotNull)).rows.count == total - null)
        #expect(try await browse("orders", filter("notes", .notEquals, "")).rows.count == total - null - empty)
        #expect(try await browse("orders", filter("notes", .notContains, "gift")).values("notes").allSatisfy { !$0.isNull })
    }

    @Test func combinesConditions() async throws {
        let paid = FilterCondition(column: "status", value: "paid"), large = FilterCondition(column: "total", op: .greaterThan, value: "300")
        let session = try await open(.postgres), orders = table("orders")
        func count(_ conditions: [FilterCondition], matchAll: Bool) async throws -> Int {
            try await session.count(orders, filter: .conditions(conditions, matchAll: matchAll)).value
        }
        let (first, second) = (try await count([paid], matchAll: true), try await count([large], matchAll: true))
        let both = try await count([paid, large], matchAll: true)
        #expect(first > 0 && second > 0)
        #expect(try await count([paid, large], matchAll: false) == first + second - both)
        var disabled = large
        disabled.isEnabled = false
        #expect(try await count([paid, disabled], matchAll: true) == first)
        #expect(try await count([], matchAll: false) == browse("orders").rows.count)
    }

    @Test func equalityFollowsTheCollationOfTheEngine() async throws {
        #expect(try await browse("users", filter("full_name", .equals, "OLIVIA PATEL")).rows.isEmpty)
        let name = try #require(try await browse("users", engine: .mysql).texts("full_name").first)
        #expect(try await !browse("users", filter("full_name", .equals, name.uppercased()), engine: .mysql).rows.isEmpty)
    }

    @Test func sorts() async throws {
        let totals = numbers(try await browse("orders", sort: [SortOrder(column: "total", ascending: false)]).texts("total"))
        #expect(totals == totals.sorted(by: >))
        // Enums sort by position, not by name.
        let statuses = try await browse("orders", sort: [SortOrder(column: "status")]).texts("status")
        #expect(statuses.first == "pending" && statuses.last == "refunded")
        // Ties keep the order of the primary key.
        let pending = try await browse("orders", filter("status", .equals, "delivered"), sort: [SortOrder(column: "status")]).texts("id").compactMap { Int($0) }
        #expect(pending == pending.sorted())
        let two = try await browse("orders", sort: [SortOrder(column: "currency"), SortOrder(column: "total", ascending: false)])
        let pairs = Array(zip(try two.texts("currency"), numbers(try two.texts("total"))))
        #expect(zip(pairs, pairs.dropFirst()).allSatisfy { $0.0 < $1.0 || ($0.0 == $1.0 && $0.1 >= $1.1) })
    }

    @Test func nullGoesWhereTheEnginePutsIt() async throws {
        let ascending = [DBCore.SortOrder(column: "last_login_at")], descending = [DBCore.SortOrder(column: "last_login_at", ascending: false)]
        #expect(try await browse("users", sort: ascending).values("last_login_at").last == .null)
        #expect(try await browse("users", sort: descending).values("last_login_at").first == .null)
        #expect(try await browse("users", sort: ascending, engine: .mysql).values("last_login_at").first == .null)
        #expect(try await browse("users", sort: descending, engine: .mysql).values("last_login_at").last == .null)
    }

    @Test func pages() async throws {
        let session = try await open(.postgres), sort = [DBCore.SortOrder(column: "status")]
        let whole = try await browse("orders", sort: sort).texts("id")
        var paged: [String] = []
        for offset in stride(from: 0, to: whole.count + 100, by: 100) {
            paged += try await session.browse(BrowseRequest(object: table("orders"), sort: sort, offset: offset, limit: 100)).texts("id")
        }
        #expect(paged == whole)
        #expect(try await session.browse(BrowseRequest(object: table("orders"), offset: -5, limit: -1)).rows.isEmpty)
        #expect(try await session.browse(BrowseRequest(object: table("orders"), offset: .max, limit: .max)).rows.isEmpty)
    }

    @Test func reportsMistakesLikeARealServer() async throws {
        #expect(await failure { _ = try await browse("orders", filter("total", .greaterThan, "a lot")) }?.isSyntax == true)
        #expect(await failure { _ = try await browse("orders", filter("id", .inList, " , ")) }?.isSyntax == true)
        #expect(serverCode(await failure { _ = try await browse("orders", filter("nope", .equals, "1")) }) == "42703")
        #expect(serverCode(await failure { _ = try await browse("orders", sort: [SortOrder(column: "nope")], engine: .mysql) }) == "1054")
        #expect(serverCode(await failure { _ = try await browse("nope") }) == "42P01")
        #expect(serverCode(await failure { _ = try await browse("nope", engine: .mysql) }) == "1146")
        // Free text is refused instead of ignored.
        #expect(await failure { _ = try await browse("orders", .raw("total > 5")) }?.isUnsupported == true)
        #expect(try await !browse("orders", .raw("  ")).rows.isEmpty)
    }

    @Test(arguments: [Engine.postgres, .mysql])
    func structure(engine: Engine) async throws {
        let session = try await open(engine)
        let orders = try await session.describe(table("orders", engine))
        #expect(orders.identityColumns == ["id"])
        #expect(orders.columns.first { $0.name == "status" }?.enumValues.contains("shipped") == true)
        #expect(orders.columns.first?.isGenerated == true)
        #expect(orders.indexes.contains { $0.columns == ["status", "placed_at"] && !$0.isUnique })
        #expect(orders.foreignKeys.map(\.target) == [table("users", engine)])
        let ddl = try #require(orders.ddl)
        #expect(ddl.contains("CREATE TABLE \(engine == .postgres ? #""public"."orders""# : "`orders`")"))
        #expect(ddl.contains("FOREIGN KEY") && ddl.contains("PRIMARY KEY") && ddl.contains(engine == .postgres ? "CREATE TYPE order_status" : "AUTO_INCREMENT"))
        #expect(orders.columns.allSatisfy { ddl.contains($0.name) && ddl.contains($0.typeName) })

        #expect(try await session.describe(table("order_items", engine)).identityColumns == ["order_id", "line"])
        let view = try await session.describe(ObjectRef(schema: table("orders", engine).schema, name: "order_summaries", kind: .view))
        #expect(view.ref.kind == .view && view.identityColumns.isEmpty && view.ddl?.hasPrefix("CREATE VIEW") == true)
        #expect(serverCode(await failure { _ = try await session.describe(table("nope", engine)) }) != nil)
    }

    @Test func schemas() async throws {
        let session = try await open(.postgres)
        #expect(try await session.listSchemas() == ["analytics", "public"])
        #expect(try await session.listObjects(schema: "analytics").map(\.ref.kind) == [.materializedView])
        #expect(try await session.listObjects(schema: nil).count == 6)
        let revenue = try await session.browse(BrowseRequest(object: ObjectRef(schema: "analytics", name: "daily_revenue", kind: .materializedView)))
        #expect(try revenue.rows.count > 50 && revenue.texts("day") == revenue.texts("day").sorted())
        #expect(try await open(.mysql).listSchemas().isEmpty)
    }
}
