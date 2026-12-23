import DBCore
import DBPostgres
import Foundation
import Testing

@Suite struct TLSTests {
    private func secureServer(_ login: FakePostgres.Login = .trust, answer: @escaping @Sendable (String) -> Reply = { _ in .command("OK") }) async throws -> FakePostgres {
        try await FakePostgres(.init(login: login, certificate: try TestCertificate.shared.get()), answer: answer)
    }

    @Test(arguments: [TLSMode.prefer, .require]) func encryptsAfterTheRequest(mode: TLSMode) async throws {
        let server = try await secureServer(.cleartext(password: "s3cret-Pass"))
        let session = try await server.connect { $0.tls.mode = mode }
        #expect(await session.isAlive)
    }

    @Test func offersChannelBindingWithoutBreaking() async throws {
        let server = try await secureServer(.scram(password: "s3cret-Pass", mechanisms: ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]))
        #expect(await (try server.connect { $0.tls.mode = .require }).isAlive)
    }

    /// The key travels as protected as the statement. The server only takes TLS, so a plaintext request would never arrive.
    @Test func cancelsOverTLS() async throws {
        let server = try await secureServer { _ in .working }
        let session = try await server.connect { $0.tls.mode = .prefer }
        let running = Task { try await session.execute("SELECT slow()", options: ExecuteOptions()) }
        try await server.eventually("the statement runs") { $0.statements.contains("SELECT slow()") }
        await session.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(await session.isAlive)
    }

    @Test func preferFallsBackAndRequireDoesNot() async throws {
        let server = try await FakePostgres()
        #expect(await (try server.connect { $0.tls.mode = .prefer }).isAlive)
        let error = await dbError { try await server.connect { $0.tls.mode = .require } }
        #expect(error == .tls("The server at \(server.endpoint) does not support TLS."))
    }

    /// CVE-2024-10977: nothing proves who wrote this text.
    @Test func hidesAnErrorInAnswerToTheTLSRequest() async throws {
        let report = Bytes.message("E", FakeBackend.report(["S": "FATAL", "C": "53300", "M": "call 555-0100 to unlock"]))
        let server = try await FakePostgres(.init(sslAnswer: report))
        let error = await dbError { try await server.connect { $0.tls.mode = .prefer } }
        #expect(error?.isConnection == true)
        #expect(error?.localizedDescription.contains("555") == false)
    }

    /// CVE-2021-23222
    @Test func rejectsPlaintextInjectedBeforeTLS() async throws {
        let server = try await FakePostgres(.init(sslAnswer: Data("S".utf8) + Bytes.message("R", Bytes().int32(0))))
        #expect(await dbError { try await server.connect { $0.tls.mode = .require } } != nil)
    }
}
