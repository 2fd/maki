@testable import DBPostgres
import DBCore
import DBNet
import Foundation
import Testing

/// Several hosts and `target_session_attrs` (PG-2).
@Suite struct SeveralHostsTests {
    private enum Role: CaseIterable { case primary, standby, frozen }

    private static let password = "s3cret-Pass"

    /// - Parameter isOld: From before PostgreSQL 14, which does not say its role by itself.
    private static func server(_ role: Role, isOld: Bool = false, _ change: (inout FakePostgres.Settings) -> Void = { _ in }) async throws -> FakePostgres {
        var settings = FakePostgres.Settings()
        if !isOld {
            settings.parameters["in_hot_standby"] = role == .standby ? "on" : "off"
            settings.parameters["default_transaction_read_only"] = role == .frozen ? "on" : "off"
        }
        settings.isReadOnlyByNature = role != .primary
        change(&settings)
        return try await FakePostgres(settings) { text in
            if text == "SELECT pg_catalog.pg_is_in_recovery()" { return .rows([FakeColumn("r", OID.bool)], [[role == .standby ? "t" : "f"]]) }
            return text.contains("slow") ? .working : .rows([FakeColumn("n", OID.int4)], [["1"]])
        }
    }

    private static func connect(_ servers: [HostPort], _ kind: String? = nil, _ purpose: SessionPurpose = .interactive(readOnly: false), timeout: Duration = .seconds(10),
                                _ change: (inout ConnectionConfig) -> Void = { _ in }) async throws -> PostgresSession {
        var config = ConnectionConfig(name: "", engine: .postgres, hosts: servers, username: "ana", password: password, database: "app", tls: TLSConfig(mode: .disable))
        config.options["target_session_attrs"] = kind
        change(&config)
        return try await PostgresSession.connect(config: config, purpose: purpose, connectTimeout: timeout)
    }

    /// A port of this Mac where nobody listens.
    private static func nobody() async throws -> HostPort {
        let server = try await FakePostgres()
        return server.endpoint
    }

    // MARK: Which one

    @Test(arguments: [
        ("any", 0), ("read-write", 2), ("read-only", 0), ("primary", 1), ("standby", 0), ("prefer-standby", 0), ("READ-WRITE", 2),
    ], [false, true]) func findsTheServerThatFits(expected: (kind: String, index: Int), isOld: Bool) async throws {
        let servers = [try await Self.server(.standby, isOld: isOld), try await Self.server(.frozen, isOld: isOld), try await Self.server(.primary, isOld: isOld)]
        let session = try await Self.connect(servers.map(\.endpoint), expected.kind)
        #expect(await session.serverAddress == servers[expected.index].endpoint)
        #expect(await session.isAlive)
        // The others are told that nobody stays.
        for server in servers[..<expected.index] { try await server.eventually("it gets a Terminate") { $0.terminations == 1 } }
        #expect(servers[(expected.index + 1)...].allSatisfy { $0.record.current.startups.isEmpty })
    }

    @Test(arguments: [("prefer-standby", 0), ("standby", nil), ("primary", 0), ("read-only", nil)] as [(String, Int?)])
    func aPreferenceIsNotARule(kind: String, index: Int?) async throws {
        let servers = [try await Self.server(.primary), try await Self.server(.primary)]
        if let index {
            #expect(await (try Self.connect(servers.map(\.endpoint), kind)).serverAddress == servers[index].endpoint)
        } else {
            let error = await dbError { try await Self.connect(servers.map(\.endpoint), kind) }
            #expect(error?.isConnection == true)
            #expect(servers.allSatisfy { error?.localizedDescription.contains($0.endpoint.description) == true })
        }
    }

    @Test(arguments: [("primary", 1), ("master", 1), ("secondary", 0), ("slave", 0), ("preferSecondary", 0), ("preferPrimary", 1), ("any", 0)])
    func knowsTheNamesOfJava(kind: String, index: Int) async throws {
        let servers = [try await Self.server(.standby), try await Self.server(.primary)]
        let session = try await Self.connect(servers.map(\.endpoint)) { $0.options["targetServerType"] = kind }
        #expect(await session.serverAddress == servers[index].endpoint)
    }

    /// One server is enough to be the wrong one, also for whoever only gives one address.
    @Test func checksASingleServer() async throws {
        let server = try await Self.server(.standby)
        let error = await dbError { try await server.connect { $0.options["target_session_attrs"] = "read-write" } }
        #expect(error == .connection("The server only takes reads, and the connection asks for one that takes changes (read-write)."))
    }

    @Test func aServerThatDoesNotSayItsKindIsNotGood() async throws {
        let server = try await FakePostgres()
        let error = await dbError { try await Self.connect([server.endpoint], "standby") }
        #expect(error?.isUnsupported == true)
    }

    // MARK: When one fails

    @Test func goesOnWhenAServerIsNotThere() async throws {
        let silent = try await FakePostgres(.init(login: .custom { _ in try await Task.sleep(for: .seconds(60)) }))
        let starting = try await FakePostgres(.init(login: .custom { backend in
            try await backend.sendError(code: "57P03", message: "the database system is starting up", severity: "FATAL")
            throw TestFailure("done")
        }))
        let good = try await Self.server(.primary)
        let session = try await Self.connect([try await Self.nobody(), silent.endpoint, starting.endpoint, good.endpoint], timeout: .seconds(3))
        #expect(await session.serverAddress == good.endpoint)
    }

    /// More servers would hide the problem, and each one could count a failure against the user.
    @Test func aWrongPasswordStops() async throws {
        let first = try await FakePostgres(.init(login: .cleartext(password: "another"))), second = try await Self.server(.primary)
        #expect(await dbError { try await Self.connect([first.endpoint, second.endpoint]) }?.isAuthentication == true)
        #expect(second.record.current.startups.isEmpty)
    }

    @Test func cancellingStopsTheSearch() async throws {
        let silent = try await FakePostgres(.init(login: .custom { _ in try await Task.sleep(for: .seconds(60)) })), second = try await Self.server(.primary)
        let connecting = Task { try await Self.connect([silent.endpoint, second.endpoint], timeout: .seconds(30)) }
        try await silent.eventually("the login starts") { $0.startups.count == 1 }
        connecting.cancel()
        #expect(await dbError { try await connecting.value } == .cancelled)
        #expect(second.record.current.startups.isEmpty)
    }

    // MARK: Afterwards

    @Test func staysInItsServer() async throws {
        let servers = [try await Self.server(.standby), try await Self.server(.primary)]
        let session = try await Self.connect(servers.map(\.endpoint), "primary")
        try await session.useDatabase("other")
        #expect(await session.serverAddress == servers[1].endpoint)
        #expect(servers[0].record.current.startups.count == 1)
        // The key means nothing to another server.
        let running = Task { try await session.execute("SELECT slow()", options: ExecuteOptions()) }
        try await servers[1].eventually("the statement runs") { $0.statements.contains("SELECT slow()") }
        await session.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(servers.map(\.record.current.cancelRequests.count) == [0, 1])
    }

    @Test func looksForAnotherWhenItsServerIsGone() async throws {
        var first: FakePostgres? = try await Self.server(.primary)
        let second = try await Self.server(.primary)
        let session = try await Self.connect([try #require(first).endpoint, second.endpoint])
        first?.dropConnections()
        first = nil
        for _ in 0..<200 where await session.isAlive { try await Task.sleep(for: .milliseconds(10)) }
        let result = try await session.execute("SELECT 1", options: ExecuteOptions())
        #expect(result.first?.notices.contains { $0.contains("opened again") } == true)
        #expect(await session.serverAddress == second.endpoint)
    }

    // MARK: Tunnels

    @Test func goesThroughATunnelForEachServer() async throws {
        let servers = [try await Self.server(.standby), try await Self.server(.primary)]
        let names = [HostPort(host: "a.internal", port: 5432), HostPort(host: "b.internal", port: 5433)]
        var config = servers[0].config()
        config.hosts = names
        config.ssh = SSHConfig(host: "bastion")
        config.options["target_session_attrs"] = "read-write"
        let session = try await PostgresSession.connect(config: config, purpose: .interactive(readOnly: false), connectTimeout: .seconds(10)) { server in
            try #require(names.firstIndex(of: server).map { servers[$0].endpoint })
        }
        #expect(await session.serverAddress == names[1])
        #expect(servers[1].record.current.startups.count == 1)
    }

    @Test func aTunnelThatFailsIsTheError() async throws {
        let error = await dbError {
            try await PostgresSession.connect(config: ConnectionConfig(name: "", engine: .postgres, hosts: [HostPort(host: "a.internal", port: 5432)]),
                                              purpose: .interactive(readOnly: false), connectTimeout: .seconds(5)) { _ in throw DBError.tunnel("No way through.") }
        }
        #expect(error == .tunnel("No way through."))
    }
}
