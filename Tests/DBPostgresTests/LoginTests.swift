@testable import DBPostgres
import DBCore
import DBNet
import Foundation
import Testing

@Suite struct LoginTests {
    static let logins: [FakePostgres.Login] = [
        .trust, .cleartext(password: "s3cret-Pass"), .md5(password: "s3cret-Pass"), .scram(password: "s3cret-Pass"),
        .scram(password: "s3cret-Pass", mechanisms: ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]),
    ]

    @Test(arguments: logins.indices) func logsIn(index: Int) async throws {
        let server = try await FakePostgres(.init(login: Self.logins[index]))
        let session = try await server.connect()
        #expect(await session.isAlive)
        #expect(await session.currentDatabase == "app")
        await session.close()
        #expect(await !session.isAlive)
        try await server.eventually("the server gets a Terminate") { $0.terminations == 1 }
    }

    /// Captured from psql 17.6 with this user, password and salt.
    @Test func md5MatchesLibpq() async throws {
        let server = try await FakePostgres(.init(login: .md5(password: "s3cret-Pass")))
        _ = try await server.connect()
        let answer = "70 00 00 00 28 6d 64 35 65 63 38 34 33 34 62 63 32 37 62 36 64 39 36 34 62 62 37 31 35 33 33 66 37 63 32 35 63 62 38 36 00"
        #expect(server.record.current.received.first?.hex.contains(answer) == true)
    }

    /// PgBouncer refuses `options` and parameters that it does not track.
    @Test func sendsOnlyParametersThatPoolersAccept() async throws {
        let server = try await FakePostgres()
        _ = try await server.connect(.agent(readOnly: true)) { $0.options["application_name"] = "reports" }
        #expect(server.record.current.startups == [["user": "ana", "database": "app", "client_encoding": "UTF8", "application_name": "reports"]])
    }

    @Test(arguments: 1..<logins.count) func reportsAWrongPasswordWithoutShowingIt(index: Int) async throws {
        let server = try await FakePostgres(.init(login: Self.logins[index]))
        let error = await dbError { try await server.connect { $0.password = "wrong-Horse" } }
        #expect(error == .authentication("password authentication failed for user \"ana\""))
        #expect(!String(reflecting: error).contains("wrong-Horse"))
    }

    @Test(arguments: [nil, ""]) func reportsAMissingPassword(password: String?) async throws {
        let server = try await FakePostgres(.init(login: .scram(password: "x")))
        #expect(await dbError { try await server.connect { $0.password = password } }?.isAuthentication == true)
    }

    /// The stream really goes to a local server; the target says that it does not.
    @Test func doesNotSendAPasswordInClearOverTheNetwork() async throws {
        let server = try await FakePostgres(.init(login: .cleartext(password: "s3cret-Pass")))
        let target = try ConnectionTarget(config: server.config(), endpoint: HostPort(host: "db.example.com", port: 5432), tlsServerName: "",
                                          connectTimeout: .seconds(5), logins: .shared)
        let stream = try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .disable), tlsServerName: "")
        let connection = PostgresConnection(stream: stream, route: try await target.route(to: target.servers[0]))
        await #expect(throws: DBError.self) { try await connection.logIn(to: target, password: "s3cret-Pass", database: nil) }
        #expect(server.record.current.received.first?.range(of: Data("s3cret-Pass".utf8)) == nil)
    }

    @Test(arguments: [("localhost", true), ("127.0.0.1", true), ("127.1.2.3", true), ("::1", true), ("10.0.0.1", false), ("localhost.evil.com", false),
                      ("127.0.0.1.evil.com", false), ("", false), ("/tmp", true)])
    func knowsWhatIsLocal(host: String, isLoopback: Bool) {
        let place = HostPort(host: host, port: 1)
        #expect(ServerRoute(server: ServerAddress(place), endpoint: place, tlsServerName: "", startsWithTLS: false).isLoopback == isLoopback)
    }

    @Test func rejectsAServerThatSkipsItsProof() async throws {
        let server = try await FakePostgres(.init(login: .custom { backend in
            try await backend.send(Bytes.message("R", Bytes().int32(10).string("SCRAM-SHA-256").int8(0)))
            _ = try await backend.readMessage()
            // Then AuthenticationOk, without AuthenticationSASLFinal.
        }))
        #expect(await dbError { try await server.connect() }?.isAuthentication == true)
    }

    @Test func rejectsAServerWithAWrongProof() async throws {
        let server = try await FakePostgres(.init(login: .custom { backend in
            try await backend.send(Bytes.message("R", Bytes().int32(10).string("SCRAM-SHA-256").int8(0)))
            let first = String(decoding: try await backend.readMessage().body.rest(), as: UTF8.self)
            let nonce = first.components(separatedBy: "r=").last ?? ""
            try await backend.send(Bytes.message("R", Bytes().int32(11).raw(Data("r=\(nonce)x,s=c2FsdHNhbHQ=,i=4096".utf8))))
            _ = try await backend.readMessage()
            try await backend.send(Bytes.message("R", Bytes().int32(12).raw(Data("v=\(Data(count: 32).base64EncodedString())".utf8))))
        }))
        #expect(await dbError { try await server.connect() }?.isAuthentication == true)
    }

    @Test func neverGivesASecondCredential() async throws {
        let server = try await FakePostgres(.init(login: .custom { backend in
            try await backend.send(Bytes.message("R", Bytes().int32(5).raw(Data([1, 2, 3, 4]))))
            _ = try await backend.readMessage()
            try await backend.send(Bytes.message("R", Bytes().int32(3)))
            _ = try await backend.readMessage()
        }))
        #expect(await dbError { try await server.connect() }?.isProtocolViolation == true)
        #expect(server.record.current.received.first?.range(of: Data("s3cret-Pass".utf8)) == nil)
    }

    @Test func namesUnsupportedMethods() async throws {
        let server = try await FakePostgres(.init(login: .custom { try await $0.send(Bytes.message("R", Bytes().int32(7))) }))
        #expect(await dbError { try await server.connect() }?.localizedDescription.contains("GSSAPI") == true)
    }

    @Test func reportsAMissingDatabase() async throws {
        let server = try await FakePostgres(.init(login: .custom { backend in
            try await backend.sendError(code: "3D000", message: "database \"app\" does not exist", severity: "FATAL")
            throw TestFailure("done")
        }))
        #expect(await dbError { try await server.connect() }?.serverError?.code == "3D000")
    }

    /// A server may list options it does not know, and send notices, before it accepts the login.
    @Test func acceptsProtocolNegotiation() async throws {
        let negotiation = Bytes.message("v", Bytes().int32(0).int32(1).string("_pq_.x"))
        let server = try await FakePostgres(.init(preamble: negotiation + Bytes.message("N", FakeBackend.report(["S": "NOTICE", "M": "hello"]))))
        #expect(await (try server.connect()).isAlive)
    }

    @Test func givesUpOnASilentServer() async throws {
        let server = try await FakePostgres(.init(login: .custom { _ in try await Task.sleep(for: .seconds(60)) }))
        let start = ContinuousClock.now
        #expect(await dbError { try await server.connect(timeout: .milliseconds(300)) }?.isTimeout == true)
        #expect(.now - start < .seconds(5))
    }

    @Test func cancellingTheTaskStopsTheLogin() async throws {
        let server = try await FakePostgres(.init(login: .custom { _ in try await Task.sleep(for: .seconds(60)) }))
        let connecting = Task { try await server.connect(timeout: .seconds(30)) }
        try await server.eventually("the login starts") { $0.startups.count == 1 }
        connecting.cancel()
        #expect(await dbError { try await connecting.value } == .cancelled)
    }

    @Test func reportsAServerThatRefuses() async throws {
        let server = try await FakePostgres(.init(login: .custom { _ in throw TestFailure("closes") }))
        #expect(await dbError { try await server.connect() }?.isConnection == true)
    }

    @Test(arguments: [
        ("PostgreSQL 16.2 on x86_64-apple-darwin", "16.2", ServerInfo(product: "PostgreSQL", version: "16.2")),
        ("CockroachDB CCL v23.1.11 (x86_64-pc-linux-gnu, built 2023/09/27 01:53:43, go1.19.10)", "13.0.0", ServerInfo(product: "CockroachDB", version: "23.1.11")),
        ("PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2 20041017 (Red Hat 3.4.2-6.fc3), Redshift 1.0.38698", "8.0.2",
         ServerInfo(product: "Redshift", version: "1.0.38698")),
        ("PostgreSQL 11.2-YB-2.19.0.0-b0 on x86_64-pc-linux-gnu", "11.2-YB-2.19.0.0-b0", ServerInfo(product: "YugabyteDB", version: "2.19.0.0-b0")),
    ]) func detectsTheServer(banner: String, reported: String, expected: ServerInfo) async throws {
        var settings = FakePostgres.Settings()
        settings.banner = banner
        settings.parameters["server_version"] = reported
        #expect(await (try FakePostgres(settings).connect()).serverInfo == expected)
    }
}
