import DBCore
import DBDrivers
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct ConnectionTesterTests {
    private let tester = ConnectionTester(SessionFactory(connectTimeout: .seconds(2)))

    @Test(arguments: Engine.allCases)
    func reportsTheServerAndTheDuration(engine: Engine) async throws {
        let server = try await FakeServers.listener(for: engine)
        let started = ContinuousClock.now
        let report = try await tester.test(makeConfig(engine, at: server.endpoint))
        #expect(!report.server.product.isEmpty)
        #expect(report.server.version.first?.isNumber == true)
        #expect(report.duration > .zero)
        #expect(report.duration <= started.duration(to: .now))
    }

    @Test func saysGoodbyeAtTheEnd() async throws {
        let server = try await FakePostgres()
        _ = try await tester.test(makeConfig(.postgres, at: server.listener.endpoint))
        try await waitUntil { server.goodbyeCount == 1 }
        #expect(server.listener.connectionCount == 1)
    }

    @Test func throwsTheErrorOfTheServerWithoutThePassword() async throws {
        let server = try await FakePostgres(password: "right")
        let error = try await failure { try await tester.test(makeConfig(.postgres, at: server.listener.endpoint, password: "wr0ng-s3cret")) }
        #expect(error == .authentication("password authentication failed for user \"app\""))
        #expect(!String(reflecting: error).contains("s3cret"))
    }

    @Test func saysThatNothingListens() async throws {
        let port = try closedPort()
        let error = try await failure { try await tester.test(makeConfig(.postgres, at: HostPort(host: "127.0.0.1", port: port))) }
        #expect(error == .connection("Nothing accepts connections at 127.0.0.1:\(port)."))
    }

    @Test(arguments: Engine.allCases)
    func aServerThatNeverAnswersHasALimit(engine: Engine) async throws {
        let server = try await FakeListener { peer in while true { _ = try await peer.readSome() } }
        let started = ContinuousClock.now
        let error = try await failure { try await tester.test(makeConfig(engine, at: server.endpoint)) }
        #expect(started.duration(to: .now) < .seconds(8))
        guard case .timeout(let message) = error else { return #expect(error == .timeout("")) }
        #expect(message.contains(server.endpoint.description) || message == "The servers did not answer in time.")
    }

    /// Opens after `delay`, and says with which purpose.
    private struct SlowProvider: SessionProviding {
        var delay: Duration
        var opened: @Sendable (SessionPurpose) -> Void = { _ in }
        func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
            opened(purpose)
            do { try await Task.sleep(for: delay) } catch { throw DBError.cancelled }
            throw DBError.unsupported("Never opens.")
        }
    }

    @Test func theWholeTestHasALimit() async throws {
        let tester = ConnectionTester(SlowProvider(delay: .seconds(30)), timeout: .milliseconds(100))
        #expect(try await failure { try await tester.test(makeConfig(.redis, at: hidden)) }
            == .timeout("The connection was not ready in time. Check that the server answers."))
        #expect(try await failure { try await tester.test(makeConfig(.redis, at: hidden, ssh: "bastion")) }
            == .timeout("The connection was not ready in time. Check that the SSH host “bastion” and the database server answer."))
    }

    @Test func canBeCancelled() async throws {
        let (opened, continuation) = AsyncStream.makeStream(of: SessionPurpose.self)
        let tester = ConnectionTester(SlowProvider(delay: .seconds(30)) { continuation.yield($0) })
        let test = Task { try await tester.test(makeConfig(.redis, at: hidden)) }
        #expect(await opened.first { _ in true } == .interactive(readOnly: false))
        test.cancel()
        #expect(try await failure { try await test.value } == .cancelled)
    }

    /// A server without read-only sessions has to fail the test of a connection that is always read-only.
    @Test func followsTheSafeMode() async throws {
        let (opened, continuation) = AsyncStream.makeStream(of: SessionPurpose.self)
        let tester = ConnectionTester(SlowProvider(delay: .zero) { continuation.yield($0) })
        var config = makeConfig(.mysql, at: hidden)
        config.safeMode = .readOnly
        #expect(try await failure { try await tester.test(config) } == .unsupported("Never opens."))
        #expect(await opened.first { _ in true } == .interactive(readOnly: true))
    }
}
