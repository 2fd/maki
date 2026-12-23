import DBCore
import Foundation
import Testing
@testable import DBNet

/// The published exchanges, both for user `user` and password `pencil`.
private struct Vector: Sendable, CustomTestStringConvertible {
    let mechanism: SCRAMClient.Mechanism, nonce: String, serverFirst: String, clientFinal: String, serverFinal: String
    var testDescription: String { mechanism.rawValue }

    static let rfc5802 = Vector(
        mechanism: .sha1, nonce: "fyko+d2lbbFgONRv9qkxdawL",
        serverFirst: "r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,s=QSXCR+Q6sek8bf92,i=4096",
        clientFinal: "c=biws,r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts=",
        serverFinal: "v=rmF9pqV8S7suAoZWja4dJRkFsKQ=")
    static let rfc7677 = Vector(
        mechanism: .sha256, nonce: "rOprNGfwEbeRWgbNEkqO",
        serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096",
        clientFinal: "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=",
        serverFinal: "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
}

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

@Suite struct SCRAMTests {
    private func started(_ vector: Vector = .rfc7677) -> SCRAMClient {
        var client = SCRAMClient(vector.mechanism, username: "user", password: "pencil", nonce: vector.nonce)
        _ = client.clientFirstMessage()
        return client
    }

    private func awaitingFinal(_ vector: Vector = .rfc7677) throws -> SCRAMClient {
        var client = started(vector)
        _ = try client.clientFinalMessage(serverFirst: Data(vector.serverFirst.utf8))
        return client
    }

    @Test(arguments: [Vector.rfc5802, .rfc7677]) private func followsThePublishedExchange(vector: Vector) throws {
        var client = SCRAMClient(vector.mechanism, username: "user", password: "pencil", nonce: vector.nonce)
        #expect(text(client.clientFirstMessage()) == "n,,n=user,r=\(vector.nonce)")
        #expect(text(try client.clientFinalMessage(serverFirst: Data(vector.serverFirst.utf8))) == vector.clientFinal)
        #expect(!client.isServerVerified)
        try client.verify(serverFinal: Data(vector.serverFinal.utf8))
        #expect(client.isServerVerified)
    }

    @Test func escapesTheUsername() {
        var client = SCRAMClient(.sha256, username: "a=b,c=\u{301}", password: "", nonce: "N")
        #expect(text(client.clientFirstMessage()) == "n,,n=a=3Db=2Cc=3D\u{301},r=N")
    }

    @Test func acceptsAnEmptyPassword() throws {
        var client = SCRAMClient(.sha256, username: "", password: "", nonce: Vector.rfc7677.nonce)
        _ = client.clientFirstMessage()
        #expect(try !client.clientFinalMessage(serverFirst: Data(Vector.rfc7677.serverFirst.utf8)).isEmpty)
    }

    @Test func noncesAreUnpredictableAndValid() {
        let nonces = Set((0..<100).map { _ in SCRAMClient.randomNonce() })
        #expect(nonces.count == 100)
        #expect(nonces.allSatisfy { $0.count == 24 && !$0.contains(",") })
    }

    @Test(arguments: ["v=AAAA", "v=", "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjk95G4=", "v=not base64"])
    func rejectsAnImpostor(message: String) throws {
        var client = try awaitingFinal()
        #expect(throws: DBError.authentication("The server could not prove its identity. It may be an impostor.")) {
            try client.verify(serverFinal: Data(message.utf8))
        }
        #expect(!client.isServerVerified)
        // No second chance.
        #expect(throws: DBError.self) { try client.verify(serverFinal: Data(Vector.rfc7677.serverFinal.utf8)) }
    }

    @Test func reportsARejectedLogin() throws {
        var client = try awaitingFinal()
        #expect(throws: DBError.authentication("The server rejected the login: invalid-proof.")) { try client.verify(serverFinal: Data("e=invalid-proof".utf8)) }
    }

    @Test(arguments: [
        "", ",", "r=", "r=rOprNGfwEbeRWgbNEkqOx", "r=rOprNGfwEbeRWgbNEkqOx,s=,i=4096", "r=rOprNGfwEbeRWgbNEkqOx,s=!!!,i=4096",
        "r=rOprNGfwEbeRWgbNEkqOx,s=QSXCR+Q6sek8bf92,i=x", "r=rOprNGfwEbeRWgbNEkqOx,s=QSXCR+Q6sek8bf92,i=99999999999999999999",
        "m=ext,r=rOprNGfwEbeRWgbNEkqOx,s=QSXCR+Q6sek8bf92,i=4096", "r=rOprNGfwEbeRWgbNEkqOé,s=QSXCR+Q6sek8bf92,i=4096",
        "r=rOprNGfwEbeRWgbNEkqOx,s=QSXCR+Q6sek8bf92,i=4096," + String(repeating: "x", count: 20000),
    ])
    func rejectsMalformedServerFirst(message: String) {
        var client = started()
        #expect(throws: DBError.protocolViolation("The server sent a malformed SCRAM message.")) {
            try client.clientFinalMessage(serverFirst: Data(message.utf8))
        }
    }

    @Test(arguments: ["rOprNGfwEbeRWgbNEkqO", "other", ""]) func rejectsAForeignNonce(nonce: String) {
        var client = started()
        #expect(throws: DBError.authentication("The server answered with a wrong SCRAM nonce.")) {
            try client.clientFinalMessage(serverFirst: Data("r=\(nonce),s=QSXCR+Q6sek8bf92,i=4096".utf8))
        }
    }

    @Test(arguments: [-1, 0, 1, 4095, 2_000_001, Int.max]) func boundsIterations(count: Int) {
        var client = started()
        let error = #expect(throws: DBError.self) {
            try client.clientFinalMessage(serverFirst: Data("r=rOprNGfwEbeRWgbNEkqOx,s=QSXCR+Q6sek8bf92,i=\(count)".utf8))
        }
        guard case .authentication = error else { return #expect(Bool(false)) }
    }

    @Test func enforcesTheOrder() throws {
        var fresh = SCRAMClient(.sha256, username: "user", password: "pencil")
        #expect(throws: DBError.self) { try fresh.verify(serverFinal: Data("v=".utf8)) }
        #expect(throws: DBError.self) { try fresh.clientFinalMessage(serverFirst: Data(Vector.rfc7677.serverFirst.utf8)) }
        #expect(!fresh.isServerVerified)
    }

    @Test func neverPrintsThePassword() {
        let client = SCRAMClient(.sha256, username: "user", password: "pencil")
        var dumped = ""
        dump(client, to: &dumped)
        for text in ["\(client)", String(reflecting: client), dumped] { #expect(!text.contains("pencil") && !text.contains(text: "70656e63696c")) }
    }

    /// RFC 4013, section 3, and passwords where dropping the wrong step would lock a PostgreSQL user out.
    @Test(arguments: [
        ("user", "user"), ("USER", "USER"), ("I\u{AD}X", "IX"), ("\u{AA}", "a"), ("\u{2168}", "IX"),
        ("a\u{A0}b", "a b"), ("a\u{200B}b", "a b"), ("e\u{301}", "\u{E9}"), ("\u{2764}\u{FE0F}", "\u{2764}"),
        ("tab\u{7}\u{AA}", "tab\u{7}\u{AA}"),  // prohibited: as typed
        ("\u{1F6E1}\u{FE0F}", "\u{1F6E1}\u{FE0F}"),  // newer than Unicode 3.2: as typed
        ("\u{AD}", "\u{AD}"),  // nothing would be left: as typed
    ])
    func preparesPasswords(input: String, expected: String) {
        // Compare bytes: `==` on strings ignores normalization.
        #expect(Array(SASLprep.prepare(input).utf8) == Array(expected.utf8))
    }
}

private extension String {
    func contains(text: String) -> Bool { range(of: text, options: .caseInsensitive) != nil }
}
