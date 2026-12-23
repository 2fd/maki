import DBCore
import DBDrivers
import Foundation
import Testing

/// What a session said of itself, from its start to its end.
struct Visit {
    let server: ServerInfo
    let guarantee: ReadOnlyGuarantee

    init(_ config: ConnectionConfig, as purpose: SessionPurpose = .interactive(readOnly: false), with factory: SessionFactory = SessionFactory(connectTimeout: .seconds(2))) async throws {
        let session = try await factory.openSession(for: config, purpose: purpose)
        (server, guarantee) = (await session.serverInfo, await session.readOnlyGuarantee)
        await session.close()
    }
}

/// How a connection starts and ends, with every engine that has servers.
@Suite(.timeLimit(.minutes(1))) struct ConnectionTests {
    @Test(arguments: Engine.allCases.filter(\.hasServers))
    func reportsTheServer(engine: Engine) async throws {
        let server = try await FakeServers.listener(for: engine), info = try await Visit(makeConfig(engine, at: server.endpoint)).server
        #expect(!info.product.isEmpty && info.version.first?.isNumber == true)
    }

    @Test func saysGoodbyeAtTheEnd() async throws {
        let server = try await FakePostgres()
        _ = try await Visit(makeConfig(.postgres, at: server.listener.endpoint))
        try await waitUntil { server.goodbyeCount == 1 }
        #expect(server.listener.connectionCount == 1)
    }

    @Test func throwsTheErrorOfTheServerWithoutThePassword() async throws {
        let server = try await FakePostgres(password: "right")
        let error = try await failure { try await Visit(makeConfig(.postgres, at: server.listener.endpoint, password: "wr0ng-s3cret")) }
        #expect(error == .authentication("password authentication failed for user \"app\""))
        #expect(!String(reflecting: error).contains("s3cret"))
    }

    @Test func saysThatNothingListens() async throws {
        let port = try closedPort()
        let error = try await failure { try await Visit(makeConfig(.postgres, at: HostPort(host: "127.0.0.1", port: port))) }
        #expect(error == .connection("Nothing accepts connections at 127.0.0.1:\(port)."))
    }

    @Test(arguments: Engine.allCases.filter(\.hasServers))
    func aServerThatNeverAnswersHasALimit(engine: Engine) async throws {
        let server = try await FakeListener { peer in while true { _ = try await peer.readSome() } }
        let started = ContinuousClock.now
        let error = try await failure { try await Visit(makeConfig(engine, at: server.endpoint)) }
        #expect(started.duration(to: .now) < .seconds(8))
        guard case .timeout(let message) = error else { return #expect(error == .timeout("")) }
        #expect(message.contains(server.endpoint.description) || message == "The servers did not answer in time.")
    }
}
