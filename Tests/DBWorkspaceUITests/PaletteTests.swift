import DBCore
import DBDesign
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct PaletteTests {
    private func fixture() async throws -> Fixture {
        let fixture = try Fixture(FakeServer([.users(), .users(3, name: "orders"), .users(3, name: "user_orders"), .view()], others: ["analytics": [], "orders_archive": []]))
        try await fixture.savedQueries.save(SavedQuery(connectionID: fixture.workspace.id, engine: .postgres, name: "Orders by month", text: "SELECT 1"))
        try await fixture.start()
        try await until { fixture.workspace.context.queries.queries.value != nil }
        return fixture
    }

    @Test func listsEverythingThatCanBeOpened() async throws {
        let fixture = try await fixture()
        fixture.workspace.perform(.openQuickly)
        let palette = try #require(fixture.workspace.palette)
        #expect(Set(palette.items.map(\.kind)) == ["Table", "View", "Saved query", "Schema", "Database"])
        palette.query = "ord"
        #expect(palette.items.map(\.title) == ["orders", "orders_archive", "Orders by month", "user_orders"])
        palette.query = "uo"
        #expect(palette.items.first?.title == "user_orders")
        #expect(palette.items.first?.match?.ranges.count == 2)
        palette.query = "zzz"
        #expect(palette.items.isEmpty)
        palette.choose()
        #expect(fixture.workspace.palette != nil)
    }

    @Test func findsTheTablesOfEverySchema() async throws {
        func elsewhere(_ name: String) -> FakeTable {
            var table = FakeTable.users(2, name: name)
            table.structure.ref.schema = "audit"
            return table
        }
        let server = FakeServer([.users(), .users(3, name: "logins"), elsewhere("login_events"), elsewhere("logins")])
        let fixture = try Fixture(server)
        try await fixture.start()
        // Nobody waits for them until they are wanted.
        #expect(server.calls(.listObjects) == 1)
        fixture.workspace.perform(.openQuickly)
        let palette = try #require(fixture.workspace.palette)
        palette.query = "login_events"
        #expect(palette.isLoading && palette.items.isEmpty)
        try await until { !palette.isLoading }
        #expect(palette.items.map(\.title) == ["login_events"] && palette.items.map(\.detail) == ["audit"])
        #expect(palette.items.first?.match != nil)
        // With the same name, the one of the current schema goes first.
        palette.query = "logins"
        #expect(palette.items.prefix(2).map(\.detail) == [nil, "audit"])
        palette.query = "audit.login"
        #expect(Set(palette.items.map(\.title)) == ["login_events", "logins"] && palette.items.allSatisfy { $0.detail == "audit" })
        palette.query = "login_events"
        palette.choose()
        let table = try fixture.table()
        #expect(table.object == ObjectRef(schema: "audit", name: "login_events"))
        try await until { table.page != nil }
        #expect(table.content.rows.count == 2)
        // Once is enough, until a refresh.
        fixture.workspace.perform(.openQuickly)
        #expect(server.calls(.listObjects) == 2)
        fixture.workspace.palette?.close()
        fixture.workspace.catalog.reload()
        try await until { !fixture.workspace.catalog.objects.isLoading }
        fixture.workspace.perform(.openQuickly)
        try await until { server.calls(.listObjects) == 4 }
    }

    @Test func aPaletteThatOpensBeforeTheConnectionFindsThemToo() async throws {
        var other = FakeTable.users(2, name: "login_events")
        other.structure.ref.schema = "audit"
        let server = FakeServer([.users(), other]), gate = server.hold(.open)
        let fixture = try Fixture(server)
        fixture.workspace.start()
        fixture.workspace.perform(.openQuickly)
        fixture.workspace.palette?.query = "login_events"
        gate.open()
        try await until { fixture.workspace.palette?.items.map(\.title) == ["login_events"] }
    }

    @Test func theKeysMoveAndChoose() async throws {
        let fixture = try await fixture()
        fixture.workspace.perform(.openQuickly)
        let palette = try #require(fixture.workspace.palette)
        palette.query = "ord"
        palette.move(by: -1)
        #expect(palette.selection == 3)
        palette.move(by: 1)
        palette.move(by: 2)
        #expect(palette.selection == 2)
        palette.choose()
        #expect(fixture.workspace.palette == nil)
        #expect(fixture.workspace.selectedTab?.model.title == "Orders by month")
        // A new text starts from the best match.
        fixture.workspace.perform(.openQuickly)
        let again = try #require(fixture.workspace.palette)
        again.query = "o"
        again.move(by: 1)
        again.query = "orders"
        #expect(again.selection == 0)
        again.choose()
        #expect(fixture.workspace.selectedTab?.model.title == "orders" && fixture.workspace.selectedTab?.isPreview == false)
    }

    @Test func choosesSchemasAndDatabases() async throws {
        let fixture = try await fixture()
        fixture.workspace.perform(.openQuickly)
        fixture.workspace.palette?.query = "audit"
        fixture.workspace.palette?.choose()
        #expect(fixture.workspace.catalog.schema == "audit")
        fixture.workspace.perform(.switchDatabase)
        let palette = try #require(fixture.workspace.palette)
        #expect(palette.items.map(\.title) == ["analytics", "orders_archive", "shop"])
        #expect(palette.items.filter(\.isCurrent).map(\.title) == ["shop"])
        palette.query = "ana"
        palette.choose()
        try await until { fixture.workspace.link.database == "analytics" }
    }

    @Test func theSameKeysCloseIt() async throws {
        let fixture = try await fixture()
        fixture.workspace.perform(.openQuickly)
        fixture.workspace.perform(.openQuickly)
        #expect(fixture.workspace.palette == nil)
        fixture.workspace.perform(.openQuickly)
        fixture.workspace.perform(.switchDatabase)
        #expect(fixture.workspace.palette?.mode == .databases)
        // Any other command does its work and does not leave it open.
        fixture.workspace.perform(.newQuery)
        #expect(fixture.workspace.palette == nil && fixture.workspace.tabs.count == 1)
    }

    @Test func itIsFastWithManyTables() async throws {
        let fixture = try Fixture(FakeServer((0..<5_000).map { FakeTable(structure: ObjectStructure(ref: ObjectRef(schema: "public", name: "customer_table_\($0)"), columns: []), rows: []) }))
        try await fixture.start()
        fixture.workspace.perform(.openQuickly)
        let palette = try #require(fixture.workspace.palette)
        let start = ContinuousClock.now
        palette.query = "cust4999"
        #expect(palette.items.first?.title == "customer_table_4999")
        #expect(.now - start < .seconds(1))
    }
}
