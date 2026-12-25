import DBCore
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

/// What a window shows before the server answers (WIN-8).
@MainActor
struct StoredSchemaTests {
    private let id = UUID(), folder = TemporaryFolder(), vault = ConnectionVault(backend: InMemoryVaultBackend())
    private var cache: SchemaCache { SchemaCache(vault: vault, folder: folder.url.appending(path: "schemas")) }

    private func server(_ tables: [String], others: [String: [FakeTable]] = [:]) -> FakeServer {
        let server = FakeServer(tables.map { .users(2, name: $0) }, others: others)
        server.state.withLock { $0.schemas = ["audit", "public"] }
        return server
    }
    private func window(_ server: FakeServer, engine: Engine = .postgres) throws -> Fixture { try Fixture(server, engine: engine, id: id, schemas: cache) }
    private func names(_ window: Fixture) -> [String]? { window.workspace.catalog.objects.value?.map(\.ref.name) }

    /// Returns when the window has nothing more to store.
    private func visit(_ server: FakeServer, _ use: (Fixture) async throws -> Void = { _ in }) async throws {
        let window = try window(server)
        try await window.start()
        try await use(window)
        let cache = cache, connection = window.workspace.connection
        for _ in 0..<200 {
            if let stored = await cache.snapshot(of: connection), stored.schema == window.workspace.catalog.schema { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        window.workspace.close()
    }

    @Test func theLastListIsThereUntilTheNewOneArrives() async throws {
        try await visit(server(["users"]))
        let server = server(["users", "orders"]), gate = server.hold(.open), window = try window(server)
        window.workspace.start()
        try await until { names(window) != nil }
        let catalog = window.workspace.catalog
        #expect(names(window) == ["users"] && catalog.objects.isLoading && catalog.schemas == ["audit", "public"] && catalog.databases == ["shop"])
        gate.open()
        try await until { !catalog.objects.isLoading }
        #expect(names(window) == ["orders", "users"])
    }

    @Test func aTableOpenedFromTheLastListLoadsWhenItConnects() async throws {
        try await visit(server(["users"]))
        let server = server(["users"]), gate = server.hold(.open), window = try window(server)
        window.workspace.start()
        try await until { names(window) != nil }
        window.workspace.open(window.ref("users"))
        let table = try window.table()
        gate.open()
        try await until { !table.isLoading }
        #expect(table.failure == nil && table.page?.result.rows.count == 2)
        #expect(server.calls(.open) == 1)
    }

    @Test func itGoesBackToTheSchemaThatWasInUse() async throws {
        try await visit(server(["users"])) { window in
            window.workspace.catalog.selectSchema("audit")
            try await until { !window.workspace.catalog.objects.isLoading }
        }
        let window = try window(server(["users"]))
        try await window.start()
        #expect(window.workspace.catalog.schema == "audit")
    }

    @Test func aSchemaThatIsGoneLeavesThePublicOne() async throws {
        try await visit(server(["users"])) { window in
            window.workspace.catalog.selectSchema("audit")
            try await until { !window.workspace.catalog.objects.isLoading }
        }
        let server = server(["users"])
        server.state.withLock { $0.schemas = ["public"] }
        let window = try window(server)
        try await window.start()
        #expect(window.workspace.catalog.schema == "public" && names(window) == ["users"])
    }

    /// The window opens where the connection says, so the list of another database would be wrong there.
    @Test func anotherDatabaseIsNotStored() async throws {
        let others = ["analytics": [FakeTable.users(1, name: "events")]]
        try await visit(server(["users"], others: others)) { window in
            window.workspace.useDatabase("analytics")
            try await until { names(window) == ["events"] && !window.workspace.catalog.objects.isLoading }
        }
        let server = server(["users"], others: others), gate = server.hold(.open), window = try window(server)
        window.workspace.start()
        try await until { names(window) != nil }
        #expect(names(window) == ["users"] && window.workspace.link.database == "shop")
        gate.open()
    }

    @Test func aListThatTheServerDeniesIsNotShownAsTrue() async throws {
        try await visit(server(["users"]))
        let server = server(["users"])
        server.fail(.listObjects, .server(ServerError(message: "permission denied", code: "42501")))
        let window = try window(server)
        window.workspace.start()
        try await until { window.workspace.catalog.objects.failure != nil }
        #expect(names(window) == nil)
    }

    @Test func withoutAConnectionTheLastListStays() async throws {
        try await visit(server(["users"]))
        let server = server(["users", "orders"])
        server.fail(.open, .connection("Connection refused."))
        let window = try window(server)
        window.workspace.start()
        try await until { window.workspace.catalog.objects.failure != nil }
        #expect(names(window) == ["users"])
        window.workspace.reconnect()
        try await until { names(window) == ["orders", "users"] }
    }
}
