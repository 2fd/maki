import DBCore
@testable import DBNet
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct HTTPSTests {
    let certificates: TestCertificates
    init() throws { certificates = try TestCertificates.shared.get() }

    private func server(_ leaf: TestCertificates.Leaf = .valid, needsClientCertificate: Bool = false) async throws -> HTTPTestServer {
        try await HTTPTestServer(identity: certificates.identity(leaf), needsClientCertificate: needsClientCertificate) { _, peer in try await peer.answer("x") }
    }

    private func client(_ mode: TLSMode = .verifyFull, authority: String? = "ca.pem", identity: ClientIdentity? = nil) async throws -> HTTPClient {
        try await HTTPClient(hosts: HTTPHosts(["127.0.0.1"]), tls: TLSConfig(mode: mode, caCertificatePath: authority.map(certificates.path), clientIdentity: identity))
    }

    private func failure(_ client: HTTPClient, _ server: HTTPTestServer) async -> DBError? {
        do { _ = try await client.send(HTTPRequest(.post, server.url(), bearerToken: "abc")) } catch { return error as? DBError }
        return nil
    }

    @Test func checksTheCertificateWithTheChosenAuthority() async throws {
        let server = try await server()
        #expect(try await client().send(HTTPRequest(.post, server.url(), bearerToken: "abc")).status == 200)
        #expect(await failure(try await client(authority: "stranger.pem"), server) == .tls("The server certificate is not signed by the chosen CA certificate."))
        #expect(server.requests.count == 1)
    }

    /// A token goes in every request, so there is no mode without checks.
    @Test(arguments: TLSMode.allCases) func everyModeChecksEverything(mode: TLSMode) async throws {
        let server = try await server(.wrongHost)
        #expect(await failure(try await client(mode), server) == .tls("The server certificate is not valid for “127.0.0.1”. It is for other.example.com."))
        #expect(await failure(HTTPClient(hosts: HTTPHosts(["127.0.0.1"])), server)
            == .tls("The server certificate is not signed by an authority that this Mac trusts. Choose its CA certificate file."))
        #expect(server.requests.isEmpty)
    }

    @Test func showsTheClientCertificate() async throws {
        let server = try await server(needsClientCertificate: true)
        let identity = ClientIdentity(format: .pem, certificate: try certificates.data("clientAll.pem"))
        #expect(await failure(try await client(identity: identity), server) == nil)
        #expect(server.clientCertificates.first == PEMCertificates.parse(String(decoding: try certificates.data("client.pem"), as: UTF8.self)).first)
        #expect(await failure(try await client(), server) 
            == .outcomeUnknown("“127.0.0.1” closed the connection. It asks for a client certificate, and there is none."))
        #expect(server.requests.count == 1)
    }

    @Test func doesNotStartWithFilesThatAreNotGood() async throws {
        await #expect(throws: DBError.self) { try await client(authority: "missing.pem") }
        await #expect(throws: DBError.self) { try await client(identity: ClientIdentity(format: .pem, certificate: Data("x".utf8))) }
    }

    /// The server accepts and then says nothing: the request never left, so nothing is unknown.
    @Test func aHandshakeThatStallsIsATimeout() async throws {
        let server = try await TestServer { _, _ in }
        let url = try #require(URL(string: "https://127.0.0.1:\(server.port)/"))
        do {
            _ = try await client().send(HTTPRequest(.post, url, body: Data("x".utf8), timeout: .milliseconds(300)))
            Issue.record("it answered")
        } catch {
            #expect(error as? DBError == .timeout("“127.0.0.1” did not answer in time."))
        }
    }
}
