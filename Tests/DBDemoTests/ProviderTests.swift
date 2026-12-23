import DBCore
import DBDemo
import Foundation
import Testing

@Suite("Demo provider")
struct ProviderTests {
    @Test(arguments: Engine.allCases)
    func opensASessionForEachEngine(engine: Engine) async throws {
        let session = try await open(engine)
        #expect(session.engine == engine)
        #expect(session.purpose == .interactive(readOnly: false))
        #expect((session is any KeyValueSession) == engine.isKeyValue)
        #expect(await session.isAlive)
        #expect(await !session.serverInfo.version.isEmpty)
        try await session.ping()
        await session.close()
        #expect(await !session.isAlive)
        let error = await failure { try await session.ping() }
        #expect(error?.isConnection == true)
    }

    @Test func dataIsTheSameOnEveryRun() async throws {
        let request = BrowseRequest(object: table("orders"), limit: 1_000)
        let first = try await open(.postgres).browse(request), second = try await open(.postgres).browse(request)
        #expect(first == second)
        let documents = BrowseRequest(object: ObjectRef(name: "customers", kind: .collection), limit: 1_000)
        #expect(try await open(.mongodb).browse(documents) == (try await open(.mongodb).browse(documents)))
        #expect(try await openKeys(.redis).scanKeys(pattern: nil, cursor: nil, limit: 1_000) == (try await openKeys(.redis).scanKeys(pattern: nil, cursor: nil, limit: 1_000)))
    }

    @Test func sessionsOfOneConnectionShareTheirData() async throws {
        let provider = DemoSessionProvider(), mine = config(.postgres), other = config(.postgres)
        let users = table("users"), noFilter = RowFilter.none
        let session = try await provider.openSession(for: mine, purpose: .interactive(readOnly: false))
        let before = try await session.count(users, filter: noFilter).value
        let columns = try await session.describe(users).columns
        try await session.apply(ChangeSet(object: users, columns: columns, changes: [.insert(values: ["email": .text("new@example.com"), "full_name": .text("New")])]))
        await session.close()

        let again = try await provider.openSession(for: mine, purpose: .agent(readOnly: true))
        #expect(try await again.count(users, filter: noFilter).value == before + 1)
        let separate = try await provider.openSession(for: other, purpose: .interactive(readOnly: false))
        #expect(try await separate.count(users, filter: noFilter).value == before)
    }

    @Test(arguments: [Engine.postgres, .mysql, .mongodb])
    func otherDatabasesAreEmpty(engine: Engine) async throws {
        let session = try await DemoSessionProvider().openSession(for: config(engine, database: "marketplace"), purpose: .interactive(readOnly: false))
        #expect(await session.currentDatabase == "marketplace")
        let databases = try await session.listDatabases()
        #expect(databases.contains("marketplace") && databases.count > 1)
        let other = try #require(databases.first { $0 != "marketplace" })
        #expect(try await !session.listObjects(schema: nil).isEmpty)
        try await session.useDatabase(other)
        #expect(await session.currentDatabase == other)
        #expect(try await session.listObjects(schema: nil).isEmpty)
        #expect(serverCode(await failure { try await session.useDatabase("nope") }) != nil)
        #expect(await session.currentDatabase == other)
    }

    @Test func exampleConnections() async throws {
        let connections = DemoData.connections + DemoData.services
        #expect(connections.count >= 10)
        #expect(Set(connections.map(\.id)).count == connections.count)
        #expect(Set(connections.map(\.engine)) == Set(Engine.allCases))
        #expect(Set(connections.map(\.environment)) == Set(ConnectionEnvironment.allCases))
        #expect(Set(connections.map(\.group)).count >= 3)
        let provider = DemoSessionProvider()
        for (index, connection) in connections.enumerated() {
            #expect(ConnectionAlias.problem(with: connection.alias, among: connections[..<index].map(\.alias)) == nil)
            #expect(connection.hosts.allSatisfy { $0.host == "localhost" || $0.host.hasSuffix(".example.com") })
            #expect(connection.problem == nil)
            #expect(!"\(connection)".contains("example-password") && !"\(connection)".contains("example-token"))
            let session = try await provider.openSession(for: connection, purpose: .interactive(readOnly: true))
            #expect(session.engine == connection.engine)
        }
    }
}

@Suite("Demo behaviour", .timeLimit(.minutes(1)))
struct BehaviorTests {
    private static let forever = Duration.seconds(3_600)

    @Test func waitsForTheDelay() async throws {
        let session = try await open(.postgres, behavior: DemoBehavior(delay: .milliseconds(40), delays: [.ping: .zero, .connect: .zero]))
        let clock = ContinuousClock()
        let slow = try await clock.measure { _ = try await session.listSchemas() }
        #expect(slow >= .milliseconds(40))
    }

    @Test(arguments: Engine.allCases)
    func cancelInterruptsExecute(engine: Engine) async throws {
        let session = try await open(engine, behavior: DemoBehavior(delays: [.execute: Self.forever]))
        let query = Task { try await session.execute("SELECT 1", options: ExecuteOptions()) }
        // The query may not have started yet when the first cancel arrives.
        let canceller = Task { while !Task.isCancelled { await session.cancel(); try? await Task.sleep(for: .milliseconds(5)) } }
        let error = await failure { _ = try await query.value }
        canceller.cancel()
        #expect(error == .cancelled)
        #expect(await session.isAlive)
    }

    @Test func cancellingTheTaskAndClosingInterruptACall() async throws {
        let session = try await open(.postgres, behavior: DemoBehavior(delays: [.browse: Self.forever]))
        let task = Task { try await session.browse(BrowseRequest(object: table("users"))) }
        task.cancel()
        #expect(await failure { _ = try await task.value } == .cancelled)

        let waiting = Task { try await session.browse(BrowseRequest(object: table("users"))) }
        await session.close()
        #expect(await failure { _ = try await waiting.value }?.isConnection == true)
    }

    @Test func executeTimesOut() async throws {
        let session = try await open(.mysql, behavior: DemoBehavior(delays: [.execute: Self.forever]))
        let error = await failure { _ = try await session.execute("SELECT 1", options: ExecuteOptions(timeout: .milliseconds(10))) }
        guard case .timeout? = error else { Issue.record("expected a timeout, got \(String(describing: error))"); return }
        #expect(await session.isAlive)
    }

    @Test func failuresCanBeTurnedOnAndOff() async throws {
        let provider = DemoSessionProvider(behavior: DemoBehavior(failures: [.connect: .authentication("Wrong password.")]))
        let postgres = config(.postgres)
        #expect(await failure { _ = try await provider.openSession(for: postgres, purpose: .interactive(readOnly: false)) } == .authentication("Wrong password."))

        provider.behavior = DemoBehavior(failures: [.browse: .server(ServerError(message: "out of memory", code: "53200"))])
        let session = try await provider.openSession(for: postgres, purpose: .interactive(readOnly: false))
        let request = BrowseRequest(object: table("users"))
        #expect(serverCode(await failure { _ = try await session.browse(request) }) == "53200")
        #expect(try await session.count(request.object, filter: .none).value > 0)

        provider.behavior.failures = [:]
        #expect(try await !session.browse(request).rows.isEmpty)
    }

    @Test func aFailedApplyChangesNothing() async throws {
        let provider = DemoSessionProvider(behavior: DemoBehavior(failures: [.apply: .outcomeUnknown("The connection dropped.")]))
        let postgres = config(.postgres), items = table("order_items")
        let session = try await provider.openSession(for: postgres, purpose: .interactive(readOnly: false))
        let columns = try await session.describe(items).columns
        let before = try await session.count(items, filter: .none)
        let change = ChangeSet(object: items, columns: columns, changes: [.delete(identity: ["order_id": .int(1), "line": .int(1)])])
        #expect(await failure { try await session.apply(change) } == .outcomeUnknown("The connection dropped."))
        // The connection is gone, and a new one works.
        #expect(await !session.isAlive)
        #expect(await failure { _ = try await session.count(items, filter: .none) }?.isConnection == true)
        provider.behavior = DemoBehavior()
        let again = try await provider.openSession(for: postgres, purpose: .interactive(readOnly: false))
        #expect(try await again.count(items, filter: .none) == before)
    }
}
