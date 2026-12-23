import CryptoKit
import Foundation

/// The server side of each password method, written from its specification.
enum FakeCredentials {
    /// `concat('md5', md5(concat(md5(concat(password, username)), random-salt)))`, from “Message Flow”, Start-up.
    static func md5(password: String, user: String, salt: Data) -> String {
        "md5" + digest(Data(digest(Data((password + user).utf8)).utf8) + salt)
    }

    private static func digest(_ data: Data) -> String { Data(Insecure.MD5.hash(data: data)).hex.filter { $0 != " " } }

    /// RFC 5802, section 3, inside the messages of “SASL Authentication”.
    static func scram(password: String, mechanisms: [String], on backend: FakeBackend) async throws {
        try await backend.send(Bytes.message("R", mechanisms.reduce(Bytes().int32(10)) { $0.string($1) }.int8(0)))
        let initial = try await backend.readMessage()
        let mechanism = initial.body.string(), isBound = mechanism == "SCRAM-SHA-256-PLUS"
        guard initial.type == "p", mechanism == "SCRAM-SHA-256" || isBound, mechanisms.contains(mechanism) else { throw TestFailure("mechanism") }
        backend.record.update { $0.mechanisms.append(mechanism) }
        let length = initial.body.int32()
        let clientFirst = String(decoding: initial.body.rest(), as: UTF8.self)
        // `n`: the client does not support channel binding. `y`: it does, and thinks that the server does not. `p`: it uses it.
        let header = isBound ? "p=tls-server-end-point,," : String(clientFirst.prefix(3))
        guard length == clientFirst.utf8.count, clientFirst.hasPrefix(header),
              isBound || header == "n,," || header == "y,," && !mechanisms.contains("SCRAM-SHA-256-PLUS") else { throw TestFailure("client-first-message") }
        backend.record.update { $0.bindingHeaders.append(header) }
        let clientFirstBare = String(clientFirst.dropFirst(header.count))
        let clientNonce = String(clientFirstBare.split(separator: ",").last?.dropFirst(2) ?? "")

        let salt = Data("0123456789abcdef".utf8), iterations = 4096
        let nonce = clientNonce + "serverpart"
        let serverFirst = "r=\(nonce),s=\(salt.base64EncodedString()),i=\(iterations)"
        try await backend.send(Bytes.message("R", Bytes().int32(11).raw(Data(serverFirst.utf8))))

        let final = try await backend.readMessage()
        let clientFinal = String(decoding: final.body.rest(), as: UTF8.self)
        let parts = clientFinal.components(separatedBy: ",p=")
        guard final.type == "p", parts.count == 2, parts[0].hasSuffix(",r=\(nonce)"), let proof = Data(base64Encoded: parts[1]) else {
            throw TestFailure("client-final-message")
        }
        guard parts[0] == "c=\((Data(header.utf8) + (isBound ? backend.endPoint : Data())).base64EncodedString()),r=\(nonce)" else {
            try await backend.sendError(code: "28000", message: "SCRAM channel binding check failed", severity: "FATAL")
            throw TestFailure("another certificate")
        }
        let salted = hi(Data(password.utf8), salt, iterations)
        let authMessage = "\(clientFirstBare),\(serverFirst),\(parts[0])"
        let storedKey = Data(SHA256.hash(data: hmac(salted, "Client Key")))
        let clientKey = Data(zip(proof, hmac(storedKey, authMessage)).map { $0 ^ $1 })
        guard Data(SHA256.hash(data: clientKey)) == storedKey else {
            try await backend.rejectLogin()
            throw TestFailure("wrong password")
        }
        let signature = hmac(hmac(salted, "Server Key"), authMessage)
        try await backend.send(Bytes.message("R", Bytes().int32(12).raw(Data("v=\(signature.base64EncodedString())".utf8))))
    }

    private static func hmac(_ key: Data, _ text: String) -> Data { hmac(key, Data(text.utf8)) }
    private static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// `Hi(str, salt, i)`
    private static func hi(_ password: Data, _ salt: Data, _ iterations: Int) -> Data {
        var last = hmac(password, salt + Data([0, 0, 0, 1])), result = [UInt8](last)
        for _ in 1..<iterations {
            last = hmac(password, last)
            for (index, byte) in last.enumerated() { result[index] ^= byte }
        }
        return Data(result)
    }
}
