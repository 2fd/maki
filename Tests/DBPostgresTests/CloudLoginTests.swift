@testable import DBPostgres
import DBCore
import DBNet
import Foundation
import Testing

/// Logins with IAM (PG-4) and with a certificate (PG-1).
@Suite struct CloudLoginTests {
    private static func verified() throws -> TLSConfig { TLSConfig(mode: .verifyFull, caCertificatePath: try TestCertificate.shared.get().authority) }

    private static func server(_ password: String, _ change: (inout FakePostgres.Settings) -> Void = { _ in }) async throws -> FakePostgres {
        var settings = FakePostgres.Settings(login: .cleartext(password: password), certificate: try TestCertificate.shared.get())
        change(&settings)
        return try await FakePostgres(settings) { _ in .rows([FakeColumn("n", OID.int4)], [["1"]]) }
    }

    // MARK: IAM

    /// AWS signs the name and the port of the database, so the ones of the tunnel or of `hostaddr` would not work.
    @Test func logsInWithTheTokenOfAmazon() async throws {
        let place = HostPort(host: TestCertificate.amazonHost, port: 5432)
        let cloud = try FakeCloud { FakeCloud.output(FakeCloud.amazonToken(place, $0)) }
        let server = try await Self.server(FakeCloud.amazonToken(place, 1)), tls = try Self.verified()
        let session = try await server.connect(as: place.host, port: place.port, logins: cloud.logins) {
            $0.tls = tls
            $0.password = "never used"
            $0.authentication = .awsIAM(AWSIdentity(profile: "work"))
        }
        #expect(await session.isAlive)
        #expect(cloud.calls == [["rds", "generate-db-auth-token", "--hostname=\(place.host)", "--port=5432", "--username=ana", "--region=us-east-1", "--profile=work"]])
        #expect(server.record.current.received.allSatisfy { $0.range(of: Data("never used".utf8)) == nil })
    }

    /// The first token is still good, so nobody asks for another one; a server that refuses it needs a new one.
    @Test func everyLoginHasATokenThatWorks() async throws {
        let tokens = (1...3).map { "ya29.token-number-\($0)-0123456789" }
        let cloud = try FakeCloud { FakeCloud.output(tokens[$0 - 1]) }, tls = try Self.verified()
        let first = try await Self.server(tokens[0]), logins = cloud.logins
        func change(_ config: inout ConnectionConfig) {
            config.tls = tls
            config.authentication = .googleIAM(GoogleIdentity(account: "ana@acme.io"))
        }
        let session = try await first.connect(as: TestCertificate.host, logins: logins, change)
        try await session.useDatabase("other")
        #expect(cloud.calls == [["sql", "generate-login-token", "--account=ana@acme.io"]])

        let second = try await Self.server(tokens[1])
        let error = await dbError { try await second.connect(as: TestCertificate.host, logins: logins, change) }
        #expect(error?.isAuthentication == true)
        #expect(error?.localizedDescription.contains("cloudsql.instances.login") == true)
        #expect(error?.localizedDescription.contains("ya29") == false)
        #expect(await (try second.connect(as: TestCertificate.host, logins: logins, change)).isAlive)
        #expect(cloud.calls.count == 2)
    }

    @Test(arguments: [TLSMode.disable, .prefer, .require]) func aTokenNeedsAServerThatIsKnown(mode: TLSMode) async throws {
        let cloud = try FakeCloud { _ in FakeCloud.output("ya29.0123456789-0123456789") }
        let server = try await Self.server("ya29.0123456789-0123456789")
        let error = await dbError {
            try await server.connect(as: TestCertificate.host, logins: cloud.logins) { $0.tls.mode = mode; $0.authentication = .googleIAM(GoogleIdentity()) }
        }
        guard case .tls = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(cloud.calls.isEmpty)
        #expect(server.record.current.received.isEmpty)
    }

    /// The tool may have to wait for the user, and the server has a limit of its own.
    @Test func theToolDoesNotUseTheTimeOfTheServer() async throws {
        let cloud = try FakeCloud { _ in
            try await Task.sleep(for: .milliseconds(3_300))
            return FakeCloud.output("ya29.0123456789-0123456789")
        }
        let server = try await Self.server("ya29.0123456789-0123456789"), tls = try Self.verified()
        let session = try await server.connect(as: TestCertificate.host, timeout: .seconds(3), logins: cloud.logins) {
            $0.tls = tls
            $0.authentication = .googleIAM(GoogleIdentity())
        }
        #expect(await session.isAlive)
    }

    @Test func cancellingStopsTheTool() async throws {
        let cloud = try FakeCloud { _ in
            do { try await Task.sleep(for: .seconds(60)) } catch { throw DBError.cancelled }
            return FakeCloud.output("")
        }
        let server = try await Self.server("x"), tls = try Self.verified()
        let connecting = Task {
            try await server.connect(as: TestCertificate.host, logins: cloud.logins) { $0.tls = tls; $0.authentication = .googleIAM(GoogleIdentity()) }
        }
        for _ in 0..<500 where cloud.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        connecting.cancel()
        #expect(await dbError { try await connecting.value } == .cancelled)
        #expect(server.record.current.received.isEmpty)
    }

    @Test func channelBindingAndATokenDoNotGoTogether() async throws {
        let cloud = try FakeCloud { _ in FakeCloud.output("") }, server = try await Self.server("x"), tls = try Self.verified()
        let error = await dbError {
            try await server.connect(as: TestCertificate.host, logins: cloud.logins) {
                $0.tls = tls
                $0.authentication = .googleIAM(GoogleIdentity())
                $0.options["channel_binding"] = "require"
            }
        }
        #expect(error?.localizedDescription.contains("Remove “channel_binding”") == true)
        #expect(cloud.calls.isEmpty)
    }

    /// What `SessionFactory` gives to a driver for an agent (D13): nothing of the login of the user is left.
    @Test func anAgentOnlyUsesItsOwnLogin() async throws {
        let server = try await Self.server("agent-Pass")
        let config = server.config {
            $0.tls.mode = .require
            $0.agentCredentials = AgentCredentials(username: "reader", password: "agent-Pass")
        }
        let purpose = SessionPurpose.agent(readOnly: true)
        _ = try await PostgresSession.connect(config: config.forSession(purpose), purpose: purpose, connectTimeout: .seconds(10))
        #expect(server.record.current.startups.map { $0["user"] } == ["reader"])
        #expect(server.record.current.received.allSatisfy { $0.range(of: Data("s3cret-Pass".utf8)) == nil })
    }

    // MARK: Certificates

    /// Without it, a server that asks for one in every connection would never get the request.
    @Test(arguments: [false, true]) func aCancelRequestShowsTheSameCertificate(startsWithTLS: Bool) async throws {
        let certificate = try TestCertificate.shared.get()
        let server = try await FakePostgres(.init(certificate: certificate, startsWithTLS: startsWithTLS, asksForCertificate: true)) { _ in .working }
        let session = try await server.connect {
            $0.tls = TLSConfig(mode: .require, clientIdentity: certificate.clientIdentity)
            $0.options["sslnegotiation"] = startsWithTLS ? "direct" : nil
        }
        let running = Task { try await session.execute("SELECT slow()", options: ExecuteOptions()) }
        try await server.eventually("the statement runs") { $0.statements.contains("SELECT slow()") }
        await session.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(server.record.current.clientCertificates == [certificate.certificate, certificate.certificate])
    }

    @Test func aServerThatNeedsACertificateRefusesTheOthers() async throws {
        let server = try await FakePostgres(.init(certificate: TestCertificate.shared.get(), asksForCertificate: true))
        #expect(await dbError { try await server.connect { $0.tls.mode = .require } } != nil)
        #expect(server.record.current.startups.isEmpty)
    }
}
