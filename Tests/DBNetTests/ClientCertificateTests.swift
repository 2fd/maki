import DBCore
@testable import DBNet
import Foundation
import Security
import Testing

@Suite(.timeLimit(.minutes(1))) struct ClientCertificateTests {
    let certificates: TestCertificates
    init() throws { certificates = try TestCertificates.shared.get() }

    private func pem(_ certificate: String = "clientChain.pem", key: String? = "client.key", _ passphrase: String? = nil) throws -> ClientIdentity {
        ClientIdentity(format: .pem, certificate: try certificates.data(certificate), privateKey: try key.map(certificates.data), passphrase: passphrase)
    }

    private func pkcs12(_ name: String, _ passphrase: String? = TestCertificates.passphrase) throws -> ClientIdentity {
        ClientIdentity(format: .pkcs12, certificate: try certificates.data(name), passphrase: passphrase)
    }

    private func server(prelude: TestServer.Prelude? = nil) async throws -> TestServer {
        try await TestServer(identity: certificates.identity(.valid), prelude: prelude, needsClientCertificate: true) { peer, _ in try await peer.echo() }
    }

    private func echo(_ server: TestServer, _ identity: ClientIdentity?, prelude: (any StartTLSPrelude)? = nil) async throws -> String {
        let tls = TLSConfig(mode: .verifyFull, caCertificatePath: certificates.authority, clientIdentity: identity)
        let stream = try await ByteStream.connect(to: server.endpoint, tls: tls, tlsServerName: TestCertificates.host, prelude: prelude, timeout: .seconds(10))
        try await stream.write(Data("ping".utf8))
        return String(decoding: try await stream.read(exactly: 4), as: UTF8.self)
    }

    private func problem(_ identity: ClientIdentity) async -> String? {
        do { _ = try await ClientCertificate.load(identity) } catch { return (error as? DBError)?.errorDescription }
        return nil
    }

    private func der(_ name: String) throws -> Data { try #require(PEMCertificates.parse(String(decoding: certificates.data(name), as: UTF8.self)).first) }

    // MARK: In a connection

    @Test func showsTheCertificateAndItsIssuers() async throws {
        let server = try await server()
        #expect(try await echo(server, try pem()) == "ping")
        #expect(server.clientCertificates.prefix(2) == [try der("client.pem"), try der("middle.pem")])
    }

    @Test func worksAfterAPrelude() async throws {
        let server = try await server(prelude: .init(requestLength: 8, reply: Data("S".utf8)))
        #expect(try await echo(server, try pem(), prelude: PostgresLikePrelude()) == "ping")
        #expect(server.clientCertificates.first == (try der("client.pem")))
    }

    @Test func readsPKCS12() async throws {
        let server = try await server()
        #expect(try await echo(server, try pkcs12("client.p12")) == "ping")
        #expect(server.clientCertificates.prefix(2) == [try der("client.pem"), try der("middle.pem")])
        let current = ClientIdentity(format: .pkcs12, certificate: try #require(OpenSSLSamples.pkcs12), passphrase: TestCertificates.passphrase)
        #expect(try await echo(server, current) == "ping")
    }

    /// Atlas gives one file with both, and others put the key or the issuer first.
    @Test func readsOneFileInAnyOrder() async throws {
        let server = try await server()
        #expect(try await echo(server, try pem("clientAll.pem", key: nil)) == "ping")
        #expect(server.clientCertificates.first == (try der("client.pem")))
    }

    @Test(arguments: ["prime256v1", "secp384r1"]) func signsWithEllipticCurves(curve: String) async throws {
        let server = try await server()
        for key in ["\(curve).key", "\(curve)-pkcs8.key"] { #expect(try await echo(server, try pem("\(curve).pem", key: key)) == "ping") }
    }

    @Test func aServerThatNeedsACertificateRefusesWithoutOne() async throws {
        let server = try await server()
        do {
            _ = try await echo(server, nil)
            Issue.record("it connected")
        } catch {
            guard case .tls(let message) = error as? DBError else { throw error }
            #expect(message.contains("certificate"))
        }
    }

    // MARK: Files

    @Test(arguments: ["client.key", "client-pkcs1.key", "client-pkcs1.der", "client-pkcs8.der", "client-aes256.key", "client-aes128.der",
                      "client-des3.key", "client-old-aes256.key", "client-old-des3.key", "clientAll.pem"])
    func readsEveryFormatOfAKey(name: String) throws {
        let expected = try certificates.data("client-pkcs1.der")
        let key = try PrivateKey.load(certificates.data(name), passphrase: TestCertificates.passphrase)
        #expect(SecKeyCopyExternalRepresentation(key, nil) as Data? == expected)
    }

    @Test func readsWhatACurrentOpenSSLEncrypts() async throws {
        let passphrase = TestCertificates.passphrase
        for text in [OpenSSLSamples.sha256, OpenSSLSamples.sha512] {
            let key = try PrivateKey.load(Data(text.utf8), passphrase: passphrase)
            let representation = try #require(SecKeyCopyExternalRepresentation(key, nil) as Data?)
            #expect(representation.suffix(32).map { String(format: "%02x", $0) }.joined() == OpenSSLSamples.secret)
            #expect(throws: DBError.tls("The passphrase of the private key is not right.")) { try PrivateKey.load(Data(text.utf8), passphrase: "x") }
        }
        #expect(throws: DBError.self) { try PrivateKey.load(Data(OpenSSLSamples.scrypt.utf8), passphrase: passphrase) }
    }

    @Test(arguments: ["client-aes256.key", "client-aes128.der", "client-des3.key", "client-old-aes256.key", "client-old-des3.key"])
    func explainsPassphrases(name: String) async throws {
        #expect(await problem(try pem(key: name)) == "The private key is encrypted. Write its passphrase.")
        for wrong in 0..<40 { #expect(await problem(try pem(key: name, "wrong \(wrong)")) == "The passphrase of the private key is not right.") }
    }

    @Test func explainsPassphrasesOfPKCS12() async throws {
        #expect(await problem(try pkcs12("client.p12", nil)) == "The client certificate is encrypted. Write its passphrase.")
        #expect(await problem(try pkcs12("client.p12", "wrong")) == "The passphrase of the client certificate is not right.")
        #expect(await problem(try pkcs12("ca.pem"))?.hasPrefix("The client certificate is not a PKCS#12 file") == true)
    }

    @Test func explainsWhatItCannotUse() async throws {
        #expect(await problem(try pem(key: "leaf.key")) == "The private key is not the one of the client certificate.")
        #expect(await problem(try pem("client.key", key: nil))?.hasPrefix("There is no client certificate in the file.") == true)
        #expect(await problem(try pem(key: "client.pem"))?.hasPrefix("There is no private key.") == true)
        #expect(await problem(try pem(key: "secp256k1.key")) == "The private key uses a curve that this Mac does not support. Use P-256 or P-384.")
        #expect(await problem(try pem(key: "client-md5.key", TestCertificates.passphrase))?.contains("openssl pkcs8 -topk8") == true)
    }

    /// The TLS of macOS does not sign with this curve, at least against itself.
    @Test func readsTheLargestCurve() async throws {
        for key in ["secp521r1.key", "secp521r1-pkcs8.key"] { #expect(await problem(try pem("secp521r1.pem", key: key)) == nil) }
    }

    @Test func brokenKeysNeverCrash() throws {
        for name in ["client-pkcs8.der", "client-aes128.der", "client-pkcs1.der"] {
            let whole = try certificates.data(name)
            for length in stride(from: 0, to: whole.count, by: 7) { _ = try? PrivateKey.load(whole.prefix(length), passphrase: "x") }
            for position in 0..<min(120, whole.count) {
                for value in [UInt8(0), 0x7F, 0x80, 0x84, 0xFF] {
                    var broken = whole
                    broken[position] = value
                    // A changed number of iterations could be valid and slow.
                    _ = try? PrivateKey.load(broken, passphrase: nil)
                }
            }
        }
        for text in ["", "-----BEGIN PRIVATE KEY-----", "-----BEGIN PRIVATE KEY-----\n-----END PRIVATE KEY-----", "-----BEGIN -----\n-----END -----",
                     "-----BEGIN PRIVATE KEY-----\nMAA=\n-----END PRIVATE KEY-----"] {
            #expect(throws: DBError.self) { try PrivateKey.load(Data(text.utf8), passphrase: nil) }
        }
    }

    @Test func refusesAKeyThatAsksForTooMuchWork() throws {
        // PBES2 with 2^31 - 1 iterations of PBKDF2, and AES-256-CBC.
        func element(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] { [tag, UInt8(content.count)] + content }
        let pbes2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D], pbkdf2 = pbes2.dropLast() + [0x0C]
        let aes: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]
        let settings = element(0x30, element(4, Array(repeating: 1, count: 8)) + element(2, [0x7F, 0xFF, 0xFF, 0xFF]))
        let parameters = element(0x30, element(0x30, element(6, Array(pbkdf2)) + settings) + element(0x30, element(6, aes) + element(4, Array(repeating: 0, count: 16))))
        let key = element(0x30, element(0x30, element(6, pbes2) + parameters) + element(4, Array(repeating: 0, count: 16)))
        #expect(throws: DBError.tls("The private key asks for too much work to decrypt it.")) { try PrivateKey.load(Data(key), passphrase: "x") }
    }
}
