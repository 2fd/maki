import DBCore
import DBPostgres
import Foundation
import Testing

/// `channel_binding` (PG-2): the login is tied to the certificate that this side saw.
@Suite struct ChannelBindingTests {
    private static let password = "s3cret-Pass", both = ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]

    private func server(_ login: FakePostgres.Login, _ change: (inout FakePostgres.Settings) -> Void = { _ in }) async throws -> FakePostgres {
        var settings = FakePostgres.Settings(login: login, certificate: try TestCertificate.shared.get())
        change(&settings)
        return try await FakePostgres(settings)
    }

    private func connect(_ server: FakePostgres, _ binding: String?, tls: TLSMode = .require) async throws -> PostgresSession {
        try await server.connect {
            $0.tls.mode = tls
            $0.options["channel_binding"] = binding
        }
    }

    @Test(arguments: ["require", "prefer"]) func usesIt(binding: String) async throws {
        let server = try await server(.scram(password: Self.password, mechanisms: Self.both))
        #expect(await (try connect(server, binding)).isAlive)
        #expect(server.record.current.mechanisms == ["SCRAM-SHA-256-PLUS"])
    }

    /// Nothing changes for a connection that does not ask for it. `y` says that this side could, so that a server that offered it notices.
    @Test(arguments: [(nil, both, "n,,"), ("disable", both, "n,,"), ("prefer", ["SCRAM-SHA-256"], "y,,")] as [(String?, [String], String)])
    func logsInWithoutIt(binding: String?, mechanisms: [String], header: String) async throws {
        let server = try await server(.scram(password: Self.password, mechanisms: mechanisms))
        #expect(await (try connect(server, binding)).isAlive)
        #expect(server.record.current.mechanisms == ["SCRAM-SHA-256"])
        #expect(server.record.current.bindingHeaders == [header])
    }

    /// PgBouncer does not have it, and an impostor would choose the login that suits it.
    @Test(arguments: [
        .scram(password: password), .cleartext(password: password), .md5(password: password), .trust,
    ] as [FakePostgres.Login]) func requireAcceptsNothingElse(login: FakePostgres.Login) async throws {
        let server = try await server(login)
        let error = await dbError { try await connect(server, "require") }
        #expect(error?.isAuthentication == true)
        #expect(error?.localizedDescription.contains("Channel binding is required") == true)
        #expect(server.record.current.received.allSatisfy { $0.range(of: Data(Self.password.utf8)) == nil })
    }

    @Test func requireNeedsTLS() async throws {
        let server = try await FakePostgres(.init(login: .scram(password: Self.password)))
        #expect(await dbError { try await connect(server, "require", tls: .disable) }?.isAuthentication == true)
        #expect(await dbError { try await connect(server, "require", tls: .prefer) }?.isAuthentication == true)
        #expect(server.record.current.mechanisms.isEmpty)
    }

    /// Somebody in the middle, with a certificate that `require` does not check, passes the messages to the real server.
    @Test(arguments: ["require", "prefer"]) func noticesAnotherCertificate(binding: String) async throws {
        let server = try await server(.scram(password: Self.password, mechanisms: Self.both)) { $0.endPoint = Data(repeating: 7, count: 32) }
        #expect(await dbError { try await connect(server, binding) } == .authentication("SCRAM channel binding check failed"))
    }

    @Test func reportsAWrongPassword() async throws {
        let server = try await server(.scram(password: "another", mechanisms: Self.both))
        #expect(await dbError { try await connect(server, "require") } == .authentication("password authentication failed for user \"ana\""))
    }
}
