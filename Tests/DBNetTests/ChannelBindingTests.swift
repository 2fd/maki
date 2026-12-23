import CryptoKit
import DBCore
@testable import DBNet
import Foundation
import Testing

/// The other side of SCRAM-SHA-256, as PostgreSQL does it: it only knows what `pg_authid` stores.
private struct Server {
    let salt = Data("0123456789abcdef".utf8), iterations = 4096
    let storedKey: Data, serverKey: Data
    /// What the server sees of its own certificate.
    let serverEndPoint: Data
    var offers = true

    init(password: String, serverEndPoint: Data) {
        let key = SymmetricKey(data: Data(password.utf8))
        var block = Self.hmac(key, salt + Data([0, 0, 0, 1])), salted = block
        for _ in 1..<iterations {
            block = Self.hmac(key, block)
            salted = Data(zip(salted, block).map { $0 ^ $1 })
        }
        storedKey = Data(SHA256.hash(data: Self.hmac(SymmetricKey(data: salted), Data("Client Key".utf8))))
        serverKey = Self.hmac(SymmetricKey(data: salted), Data("Server Key".utf8))
        self.serverEndPoint = serverEndPoint
    }

    static func hmac(_ key: SymmetricKey, _ message: Data) -> Data { Data(HMAC<SHA256>.authenticationCode(for: message, using: key)) }

    /// Runs the whole login. Throws with the reason of the server.
    func login(_ client: inout SCRAMClient) throws {
        let first = String(decoding: client.clientFirstMessage(), as: UTF8.self)
        let bare = try #require(first.range(of: ",,")).upperBound
        let nonce = try #require(first.range(of: ",r=")).upperBound
        let serverFirst = "r=\(first[nonce...])server,s=\(salt.base64EncodedString()),i=\(iterations)"
        let final = String(decoding: try client.clientFinalMessage(serverFirst: Data(serverFirst.utf8)), as: UTF8.self)
        let proofStart = try #require(final.range(of: ",p="))
        let binding = try #require(Data(base64Encoded: String(final.dropFirst(2).prefix { $0 != "," })))

        let header = Data(first[..<bare].utf8)
        switch first.prefix(1) {
        case "p": guard binding == header + serverEndPoint else { throw TestFailure("channel binding check failed") }
        case "y" where offers: throw TestFailure("the client does not see the offer")
        default: guard binding == header else { throw TestFailure("another header") }
        }
        let message = Data("\(first[bare...]),\(serverFirst),\(final[..<proofStart.lowerBound])".utf8)
        let signature = Self.hmac(SymmetricKey(data: storedKey), message)
        let proof = try #require(Data(base64Encoded: String(final[proofStart.upperBound...])))
        guard Data(SHA256.hash(data: Data(zip(proof, signature).map { $0 ^ $1 }))) == storedKey else { throw TestFailure("wrong password") }
        try client.verify(serverFinal: Data("v=\(Self.hmac(SymmetricKey(data: serverKey), message).base64EncodedString())".utf8))
    }
}

@Suite(.timeLimit(.minutes(1))) struct ChannelBindingTests {
    private static let both = ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"], plain = ["SCRAM-SHA-256"]
    private let hash = Data(repeating: 7, count: 32)

    private func choose(_ policy: ChannelBinding, _ offered: [String], isEncrypted: Bool = true, hash: Data?) throws(DBError) -> SCRAMClient.Binding {
        try policy.choose(.sha256, offered: offered, isEncrypted: isEncrypted, serverEndPoint: hash)
    }

    private func client(_ binding: SCRAMClient.Binding, password: String = "pencil") -> SCRAMClient {
        SCRAMClient(.sha256, username: "", password: password, binding: binding)
    }

    // MARK: Choosing

    @Test func usesItWhenTheServerOffersIt() throws {
        for policy in [ChannelBinding.prefer, .require] { #expect(try choose(policy, Self.both, hash: hash) == .serverEndPoint(hash)) }
        #expect(try choose(.disable, Self.both, hash: hash) == .unsupported)
        #expect(client(.serverEndPoint(hash)).name == "SCRAM-SHA-256-PLUS")
        #expect(client(.notOffered).name == "SCRAM-SHA-256" && client(.unsupported).name == "SCRAM-SHA-256")
    }

    @Test func saysThatItWasNotOffered() throws {
        #expect(try choose(.prefer, Self.plain, hash: hash) == .notOffered)
        #expect(try choose(.disable, Self.plain, hash: hash) == .unsupported)
        #expect(try choose(.prefer, Self.plain, isEncrypted: false, hash: nil) == .unsupported)
        var client = client(.notOffered)
        #expect(client.clientFirstMessage().starts(with: Data("y,,n=,r=".utf8)))
    }

    @Test func requireFailsClosed() {
        for (offered, isEncrypted, hash) in [(Self.plain, true, Data?.some(hash)), ([], true, hash), (Self.both, false, nil), (Self.both, true, nil)] {
            let error = #expect(throws: DBError.self) { try choose(.require, offered, isEncrypted: isEncrypted, hash: hash) }
            guard case .authentication(let message) = error else { return #expect(Bool(false)) }
            #expect(message.contains("not sent"))
        }
    }

    /// Without this, an impostor would turn the protection off with a certificate of its choice, or by taking TLS away.
    @Test func preferNoticesWhatOnlyAnImpostorDoes() {
        #expect(throws: DBError.self) { try choose(.prefer, Self.both, hash: nil) }
        #expect(throws: DBError.self) { try choose(.prefer, Self.both, isEncrypted: false, hash: nil) }
    }

    // MARK: Logging in

    @Test func aBoundLoginProvesBothSides() throws {
        let server = Server(password: "pencil", serverEndPoint: hash)
        var client = client(.serverEndPoint(hash))
        #expect(!client.isChannelBound)
        try server.login(&client)
        #expect(client.isServerVerified && client.isChannelBound)
    }

    @Test func aLoginWithoutItIsNeverCalledBound() throws {
        var server = Server(password: "pencil", serverEndPoint: hash)
        var unsupported = client(.unsupported), notOffered = client(.notOffered)
        try server.login(&unsupported)
        #expect(unsupported.isServerVerified && !unsupported.isChannelBound)
        #expect(throws: TestFailure.self) { try server.login(&notOffered) }
        server.offers = false
        notOffered = client(.notOffered)
        try server.login(&notOffered)
        #expect(notOffered.isServerVerified && !notOffered.isChannelBound)
    }

    @Test func anotherCertificateInTheMiddleFails() {
        let server = Server(password: "pencil", serverEndPoint: Data(repeating: 8, count: 32))
        var client = client(.serverEndPoint(hash))
        #expect(throws: TestFailure.self) { try server.login(&client) }
        #expect(!client.isChannelBound)
    }

    // MARK: The hash of the certificate

    /// RFC 5929: the hash of the signature, and SHA-256 instead of SHA-1.
    @Test(arguments: ["rsa-sha1", "rsa-sha256", "rsa-sha384", "rsa-sha512", "ecdsa-sha1", "ecdsa-sha256", "ecdsa-sha384", "ecdsa-sha512",
                      "pss-sha256", "pss-sha384", "pss-sha512"])
    func choosesTheHashByTheSignature(name: String) throws {
        let certificates = try TestCertificates.shared.get()
        let der = try #require(PEMBlock.all(in: certificates.data("\(name).pem")).first).content
        let expected = switch name.suffix(3) {
        case "384": Data(SHA384.hash(data: der))
        case "512": Data(SHA512.hash(data: der))
        default: Data(SHA256.hash(data: der))
        }
        #expect(ServerEndPoint.hash(ofCertificate: der) == expected)
    }

    @Test func knowsWhatItDoesNotDefine() throws {
        let certificates = try TestCertificates.shared.get()
        var der = try #require(PEMBlock.all(in: certificates.data("rsa-sha224.pem")).first).content
        #expect(ServerEndPoint.hash(ofCertificate: der)?.map { String(format: "%02x", $0) }.joined() == String(decoding: try certificates.data("rsa-sha224.hash"), as: UTF8.self).trimmingCharacters(in: .newlines))
        let sha224 = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 1, 1, 14])
        while let range = der.range(of: sha224) { der[range.upperBound - 1] = 99 }
        #expect(ServerEndPoint.hash(ofCertificate: der) == nil)
        for length in stride(from: 0, to: der.count, by: 11) { _ = ServerEndPoint.hash(ofCertificate: der.prefix(length)) }
        #expect(ServerEndPoint.hash(ofCertificate: Data()) == nil)
    }

    @Test(arguments: ["rsa-sha384", "rsa-sha512"]) func takesTheCertificateOfTheConnection(name: String) async throws {
        let certificates = try TestCertificates.shared.get()
        let server = try await TestServer(identity: certificates.identity(named: name)) { peer, _ in try await peer.echo() }
        let stream = try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .require), tlsServerName: TestCertificates.host)
        let der = try #require(PEMBlock.all(in: certificates.data("\(name).pem")).first).content
        #expect(try ChannelBinding.require.choose(offered: Self.both, over: stream) == .serverEndPoint(try #require(ServerEndPoint.hash(ofCertificate: der))))
        #expect(stream.peerCertificateSHA256 == Data(SHA256.hash(data: der)))
    }

    @Test func aPlaintextConnectionHasNothingToBindTo() async throws {
        let server = try await TestServer { peer, _ in try await peer.echo() }
        let stream = try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .disable), tlsServerName: "")
        #expect(throws: DBError.self) { try ChannelBinding.require.choose(offered: Self.both, over: stream) }
        #expect(try ChannelBinding.prefer.choose(offered: Self.plain, over: stream) == .unsupported)
    }
}
