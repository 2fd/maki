import DBCore
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct SessionLinkTests {
    private func link(_ server: FakeServer, safeMode: SafeMode = .off) -> SessionLink {
        SessionLink(config: ConnectionConfig(name: "Shop", engine: .postgres, hosts: [HostPort(host: "localhost", port: 5432)], database: "shop", safeMode: safeMode), provider: server)
    }

    @Test func opensOneSessionForCallsAtTheSameTime() async throws {
        let server = FakeServer()
        let gate = server.hold(.open)
        let link = link(server)
        async let first = link.read { try await $0.listSchemas() }
        async let second = link.read { try await $0.listDatabases() }
        try await until { server.calls(.open) == 1 }
        #expect(link.status == .connecting)
        gate.open()
        _ = try await (first, second)
        #expect(server.calls(.open) == 1)
        #expect(link.status == .connected(ServerInfo(product: "PostgreSQL", version: "17.2")))
        #expect(link.database == "shop")
    }

    @Test func aReadIsRepeatedOnceOnANewSession() async throws {
        let server = FakeServer()
        let link = link(server)
        try await link.connect()
        await server.dropSessions()
        let schemas = try await link.read { try await $0.listSchemas() }
        #expect(schemas == ["public", "audit"])
        #expect(server.calls(.open) == 2)
    }

    @Test func theNewSessionGoesBackToTheDatabase() async throws {
        let server = FakeServer(others: ["other": [.log()]])
        let link = link(server)
        try await link.useDatabase("other")
        await server.dropSessions()
        let objects = try await link.read { try await $0.listObjects(schema: nil) }
        #expect(objects.map(\.ref.name) == ["log"])
        #expect(link.database == "other")
    }

    @Test func aReadGivesUpAfterTheSecondDrop() async throws {
        let server = FakeServer()
        server.fail(.listSchemas, .connection("Reset by peer."), .connection("Reset again."))
        let link = link(server)
        await #expect(throws: DBError.connection("Reset again.")) { try await link.read { try await $0.listSchemas() } }
        #expect(server.calls(.listSchemas) == 2)
    }

    @Test(arguments: [DBError.connection("Gone."), .outcomeUnknown("Gone while saving.")])
    func aWriteIsNeverRepeated(_ error: DBError) async throws {
        let server = FakeServer()
        server.fail(.apply, error)
        let link = link(server)
        let changes = ChangeSet(object: FakeTable.users().ref, columns: FakeTable.userColumns, changes: [.delete(identity: ["id": .int(1)])])
        try await link.connect()
        await #expect(throws: error) { try await link.write(in: .database("shop")) { try await $0.apply(changes) } }
        #expect(server.calls(.apply) == 1)
        #expect(!link.isWriting)
        // The next call works again.
        _ = try await link.read { try await $0.listSchemas() }
        #expect(server.calls(.open) == 2)
    }

    @Test func aWriteForAnotherDatabaseDoesNotReachTheServer() async throws {
        let server = FakeServer(others: ["other": [.users()]])
        let link = link(server)
        try await link.useDatabase("other")
        await #expect(throws: DBError.self) { try await link.write(in: .database("shop")) { try await $0.apply(ChangeSet(object: FakeTable.users().ref, columns: [], changes: [])) } }
        #expect(server.calls(.apply) == 0)
    }

    @Test func theDatabaseCannotChangeWhileSaving() async throws {
        let server = FakeServer(others: ["other": []])
        let link = link(server)
        try await link.connect()
        let gate = server.hold(.apply)
        let saving = Task { try await link.write(in: .database("shop")) { try await $0.apply(ChangeSet(object: FakeTable.users().ref, columns: [], changes: [])) } }
        try await until { server.calls(.apply) == 1 }
        await #expect(throws: DBError.self) { try await link.useDatabase("other") }
        gate.open()
        try await saving.value
        try await link.useDatabase("other")
        #expect(link.database == "other")
    }

    @Test func aSessionThatOpensAfterDisconnectingIsClosed() async throws {
        let server = FakeServer()
        let gate = server.hold(.open)
        let link = link(server)
        let connecting = Task { try await link.connect() }
        try await until { server.calls(.open) == 1 }
        link.disconnect()
        gate.open()
        await #expect(throws: (any Error).self) { try await connecting.value }
        #expect(link.status == .disconnected)
        try await until { server.state.withLock { $0.sessions.count } == 1 }
        let session = try #require(server.state.withLock { $0.sessions.first })
        #expect(await session.isClosedSoon)
    }

    @Test func aRefusedConnectionSaysWhyAndCanBeTriedAgain() async throws {
        let server = FakeServer()
        server.fail(.open, .authentication("Password authentication failed for user “app”."))
        let link = link(server)
        await #expect(throws: DBError.self) { try await link.connect() }
        var failure = Failure("Password authentication failed for user “app”.")
        failure.isAboutLogin = true
        #expect(link.status == .failed(failure))
        try await link.connect()
        #expect(link.status == .connected(ServerInfo(product: "PostgreSQL", version: "17.2")))
    }

    @Test func readOnlySafeModeAsksForAReadOnlySession() async throws {
        let server = FakeServer()
        try await link(server, safeMode: .readOnly).connect()
        try await link(server, safeMode: .confirmWrites).connect()
        #expect(server.purposes == [.interactive(readOnly: true), .interactive(readOnly: false)])
    }

    @Test func nothingOpensAfterClosing() async throws {
        let server = FakeServer()
        let link = link(server)
        link.close()
        await #expect(throws: DBError.cancelled) { try await link.connect() }
        #expect(server.calls(.open) == 0)
    }
}
