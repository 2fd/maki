@testable import DBPostgres
import DBCore
import DBNet
import Foundation
import Testing

/// What a connection string asks for (PG-2), and that nothing of it is ignored in silence (SVC-2).
@Suite struct ConnectParametersTests {
    private static let certificate = Result { try TestCertificate.shared.get() }

    // MARK: Startup message

    /// The ones that every service and pooler takes. PgBouncer refuses what it does not track, and Neon, PlanetScale, Azure and Cloud SQL use it;
    /// Supabase has its own. They are the ones of psql, which all of them document.
    @Test func poolersTakeTheParametersOfEveryConnection() async throws {
        let server = try await FakePostgres(.init(knownParameters: ["user", "database", "client_encoding", "application_name"]))
        #expect(await (try server.connect(.agent(readOnly: true))).isAlive)
        #expect(server.record.current.startups.map { $0.keys.sorted() } == [["application_name", "client_encoding", "database", "user"]])
    }

    @Test(arguments: ["-c search_path=shop,public -c statement_timeout=5s", "endpoint=ep-cool-darkness-a1b2c3d4", "-c default_transaction_read_only=on"])
    func sendsOptionsAsTheyAre(options: String) async throws {
        let server = try await FakePostgres()
        _ = try await server.connect { $0.options["options"] = options }
        #expect(server.record.current.startups.first?["options"] == options)
    }

    @Test func explainsAPoolerThatDoesNotTakeOptions() async throws {
        let server = try await FakePostgres(.init(knownParameters: ["user", "database", "client_encoding", "application_name"]))
        let error = await dbError { try await server.connect { $0.options["options"] = "-c statement_timeout=5s" } }?.serverError
        #expect(error?.message == "unsupported startup parameter: options")
        #expect(error?.hint?.contains("without the pooler") == true)
    }

    // MARK: Values

    @Test(arguments: [("channel_binding", "requir"), ("sslnegotiation", "tls"), ("target_session_attrs", "writable"), ("targetServerType", "leader")])
    func doesNotConnectWithAValueThatItDoesNotKnow(name: String, value: String) async throws {
        let server = try await FakePostgres()
        #expect(await dbError { try await server.connect { $0.options[name] = value } }?.localizedDescription.contains("“\(name)”") == true)
        #expect(server.record.current.received.isEmpty)
    }

    /// Which one wins would depend on the order of a dictionary.
    @Test func doesNotChooseBetweenTwoValues() async throws {
        let server = try await FakePostgres()
        let error = await dbError { try await server.connect { $0.options.merge(["channel_binding": "require", "channelBinding": "disable"]) { $1 } } }
        #expect(error?.isUnsupported == true)
        #expect(server.record.current.received.isEmpty)
        // The same value twice says one thing.
        #expect(await (try server.connect { $0.options.merge(["channel_binding": "disable", "channelBinding": "disable"]) { $1 } }).isAlive)
    }

    @Test(arguments: [("30", .seconds(30)), (" 45 ", .seconds(45)), ("1", .seconds(2)), ("0", .seconds(600)), ("soon", .seconds(15)), ("", .seconds(15)), ("99999999", .seconds(600))]
        as [(String, Duration)])
    func waitsAsLongAsTheConnectionSays(value: String, limit: Duration) throws {
        let config = ConnectionConfig(name: "", engine: .postgres, hosts: [HostPort(host: "a", port: 1)], options: ["connect_timeout": value])
        #expect(try ConnectionTarget(config: config, connectTimeout: .seconds(15), logins: .shared, reach: nil).connectTimeout == limit)
    }

    @Test func connectTimeoutCountsForTheWholeLogin() async throws {
        let server = try await FakePostgres(.init(login: .custom { _ in try await Task.sleep(for: .seconds(60)) }))
        let start = ContinuousClock.now
        #expect(await dbError { try await server.connect(timeout: .seconds(60)) { $0.options["connect_timeout"] = "2" } }?.isTimeout == true)
        #expect(.now - start < .seconds(20))
    }

    // MARK: Address

    /// The name is only for TLS and for the server. Nobody looks it up: `.invalid` does not exist.
    @Test func hostaddrIsWhereItConnects() async throws {
        let server = try await FakePostgres()
        let session = try await server.connect(as: "db.invalid")
        #expect(await session.serverAddress == server.endpoint)
        let plain = await dbError { try await server.connect(as: "db.invalid") { $0.options["hostaddr"] = nil } }
        #expect(plain?.isConnection == true)
        #expect(await dbError { try await server.connect(as: "db.invalid") { $0.options["hostaddr"] = "127.0.0.1,127.0.0.2" } } != nil)
        #expect(await dbError { try await server.connect(as: "db.invalid") { $0.options["hostaddr"] = "db.example.com" } } != nil)
    }

    @Test func checksTheNameAndNotTheAddress() async throws {
        let certificate = try Self.certificate.get()
        let server = try await FakePostgres(.init(certificate: certificate))
        let tls = TLSConfig(mode: .verifyFull, caCertificatePath: certificate.authority)
        #expect(await (try server.connect(as: TestCertificate.host) { $0.tls = tls }).isAlive)
        guard case .tls = await dbError({ try await server.connect(as: "other.example.com") { $0.tls = tls } }) else { Issue.record("the name was not checked"); return }
    }

    // MARK: TLS from the first byte

    @Test func startsWithTLSAndCancelsInTheSameWay() async throws {
        let server = try await FakePostgres(.init(certificate: Self.certificate.get(), startsWithTLS: true)) { _ in .working }
        let session = try await server.connect {
            $0.tls.mode = .require
            $0.options["sslnegotiation"] = "direct"
        }
        let running = Task { try await session.execute("SELECT slow()", options: ExecuteOptions()) }
        try await server.eventually("the statement runs") { $0.statements.contains("SELECT slow()") }
        await session.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(await session.isAlive)
        #expect(server.record.current.cancelRequests.count == 1)
    }

    @Test(arguments: [TLSMode.disable, .prefer]) func directTLSNeedsAModeThatRequiresIt(mode: TLSMode) async throws {
        let server = try await FakePostgres(.init(certificate: Self.certificate.get(), startsWithTLS: true))
        let error = await dbError { try await server.connect { $0.tls.mode = mode; $0.options["sslnegotiation"] = "direct" } }
        guard case .tls = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test func aServerWithoutDirectTLSFails() async throws {
        let server = try await FakePostgres(.init(certificate: Self.certificate.get()))
        #expect(await dbError { try await server.connect(timeout: .seconds(1)) { $0.tls.mode = .require; $0.options["sslnegotiation"] = "direct" } } != nil)
    }

    // MARK: Unix sockets

    private static func socket(_ change: (inout ConnectionConfig) -> Void = { _ in }) -> ConnectionConfig {
        var config = ConnectionConfig(name: "", engine: .postgres, hosts: [HostPort(host: "/tmp/maki-nothing/acme:us-east1:main", port: 5433)], username: "ana", password: "s3cret-Pass",
                                      tls: TLSConfig(mode: .disable))
        change(&config)
        return config
    }

    private func failure(_ config: ConnectionConfig) async -> DBError? {
        await dbError { try await PostgresSession.connect(config: config, purpose: .interactive(readOnly: false), connectTimeout: .seconds(5)) }
    }

    @Test func namesTheSocketAsLibpqDoes() async throws {
        #expect(await failure(Self.socket())?.localizedDescription.contains("/tmp/maki-nothing/acme:us-east1:main/.s.PGSQL.5433") == true)
        // The other way in, for whoever gives the address too.
        let config = Self.socket(), host = config.hosts[0]
        let error = await dbError {
            try await PostgresSession.connect(config: config, purpose: .interactive(readOnly: false), endpoint: host, tlsServerName: host.host, connectTimeout: .seconds(5))
        }
        #expect(error?.localizedDescription.contains("/.s.PGSQL.5433") == true)
    }

    /// Going on without what the connection asks for would be a promise that nobody keeps.
    @Test func aSocketHasNoTLSNorTunnel() async throws {
        guard case .tls = await failure(Self.socket { $0.tls.mode = .verifyFull }) else { Issue.record("TLS was ignored"); return }
        #expect(await failure(Self.socket { $0.ssh = SSHConfig(host: "bastion") })?.localizedDescription.contains("SSH tunnel") == true)
        #expect(await failure(Self.socket { $0.authentication = .googleIAM(GoogleIdentity()) })?.isAuthentication == true)
    }

    @Test(.enabled(if: FakePostgres.canListenAtASocket, "This sandbox does not allow Unix sockets")) func connectsThroughASocket() async throws {
        let folder = "\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/m\(UInt16.random(in: 0...UInt16.max))"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let server = try await FakePostgres(.init(login: .cleartext(password: "s3cret-Pass")), socket: "\(folder)/.s.PGSQL.5433") { _ in .working }
        let session = try await PostgresSession.connect(config: Self.socket { $0.hosts = [HostPort(host: folder, port: 5433)] }, purpose: .interactive(readOnly: false),
                                                        connectTimeout: .seconds(5))
        let running = Task { try await session.execute("SELECT slow()", options: ExecuteOptions()) }
        try await server.eventually("the statement runs") { $0.statements.contains("SELECT slow()") }
        await session.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
    }
}
