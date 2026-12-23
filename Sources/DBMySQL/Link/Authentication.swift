import CryptoKit
import DBCore
import DBNet
import Foundation
import Security

/// Authentication plugins this client knows.
enum AuthenticationMethod: String {
    case nativePassword = "mysql_native_password"
    case cachingSHA2 = "caching_sha2_password"
    case clearPassword = "mysql_clear_password"

    private static let nonceLength = 20

    /// First answer to the server, which proves that the client knows the password.
    func response(password: String, nonce: Data, isEncrypted: Bool) throws -> Data {
        switch self {
        case .nativePassword:
            guard !password.isEmpty else { return Data() }
            guard nonce.count == Self.nonceLength else { throw WireReader.malformed }
            // SHA1(password) XOR SHA1(nonce + SHA1(SHA1(password)))
            let hash = Data(Insecure.SHA1.hash(data: Data(password.utf8)))
            let mask = Data(Insecure.SHA1.hash(data: nonce + Data(Insecure.SHA1.hash(data: hash))))
            return hash.xor(mask)
        case .cachingSHA2:
            guard !password.isEmpty else { return Data() }
            guard nonce.count == Self.nonceLength else { throw WireReader.malformed }
            // SHA256(password) XOR SHA256(SHA256(SHA256(password)) + nonce)
            let hash = Data(SHA256.hash(data: Data(password.utf8)))
            let mask = Data(SHA256.hash(data: Data(SHA256.hash(data: hash)) + nonce))
            return hash.xor(mask)
        case .clearPassword:
            guard isEncrypted else {
                throw DBError.authentication("The server asks for the password without encryption. Turn on TLS for this connection to allow it.")
            }
            return Self.nulTerminated(password)
        }
    }

    static func nulTerminated(_ password: String) -> Data { Data(password.utf8) + [0] }

    /// Password for the full authentication of `caching_sha2_password` without TLS: mixed with the nonce, so that a copy of it
    /// cannot be sent again, and encrypted with the key that the server gave.
    static func encrypted(password: String, nonce: Data, publicKeyPEM: Data) throws -> Data {
        guard nonce.count == nonceLength else { throw WireReader.malformed }
        let base64 = String(decoding: publicKeyPEM, as: UTF8.self).split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let der = Data(base64Encoded: base64), let key = SecKeyCreateWithData(der as CFData, attributes, nil) else {
            throw DBError.protocolViolation("The server sent an invalid public key.")
        }
        let secret = nulTerminated(password)
        let mask = Data((0..<secret.count).map { nonce[nonce.startIndex + $0 % nonce.count] })
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, secret.xor(mask) as CFData, nil) else {
            throw DBError.authentication("The password could not be encrypted with the key of the server. Turn on TLS for this connection.")
        }
        return encrypted as Data
    }
}

private extension Data {
    /// Both have the same length.
    func xor(_ mask: Data) -> Data { Data(zip(self, mask).map { $0 ^ $1 }) }
}

/// Who logs in. Printing it never shows the password (CON-9).
struct Credentials: Sendable, CustomStringConvertible, CustomReflectable {
    let username: String
    let password: String
    var description: String { username }
    var customMirror: Mirror { Mirror(self, children: ["username": username]) }

    init(username: String?, password: String?) throws {
        self.username = username ?? ""
        self.password = password ?? ""
        // The protocol ends both with a zero byte.
        guard !self.username.utf8.contains(0), !self.password.utf8.contains(0) else {
            throw DBError.authentication("The user and the password cannot contain a zero byte.")
        }
    }
}

/// The server knows the user and does not let it start in the database that the login names.
struct UnavailableDatabase: Error { let reason: DBError }

/// The exchange between the greeting and the first OK packet.
struct LoginExchange {
    let greeting: Greeting
    let credentials: Credentials
    let database: String?
    let capabilities: Capabilities
    let isEncrypted: Bool

    /// Enough for every legitimate exchange; a hostile server could go on for ever.
    private static let maximumRounds = 8
    private static let requestPublicKey = Data([2])

    nonisolated(nonsending) func run(on channel: PacketChannel) async throws -> CompletionPacket {
        // For an unknown plugin any answer works: the server then names the one that the account uses.
        var method = AuthenticationMethod(rawValue: greeting.authenticationPlugin) ?? .nativePassword
        if method == .clearPassword { method = .nativePassword }
        var nonce = greeting.nonce
        var isWaitingForKey = false
        let first = try method.response(password: credentials.password, nonce: nonce, isEncrypted: isEncrypted)
        try await channel.send(HandshakeResponse(
            capabilities: capabilities, username: credentials.username, authentication: first, database: database,
            authenticationPlugin: method.rawValue, attributes: [("program_name", AppIdentity.appName)]).payload)

        for _ in 0..<Self.maximumRounds {
            let packet = try await channel.receiveSmall()
            switch packet.first {
            case 0x00:
                return try CompletionPacket(ok: packet)
            case ErrorPacket.header:
                throw explain(try ErrorPacket(packet).serverError)
            case 0xFE:
                var reader = WireReader(packet)
                try reader.skip(1)
                guard !reader.isAtEnd else { throw DBError.unsupported("The account uses the password format of MySQL 4.0, which is not secure.") }
                let plugin = String(decoding: reader.nulTerminatedBytes(), as: UTF8.self)
                guard let requested = AuthenticationMethod(rawValue: plugin) else {
                    throw DBError.unsupported("The account uses the authentication plugin “\(plugin.prefix(64))”, which is not supported.")
                }
                method = requested
                nonce = reader.rest().withoutTrailingZero
                isWaitingForKey = false
                try await channel.send(method.response(password: credentials.password, nonce: nonce, isEncrypted: isEncrypted))
            case 0x01 where method == .cachingSHA2 && isWaitingForKey:
                isWaitingForKey = false
                try await channel.send(AuthenticationMethod.encrypted(password: credentials.password, nonce: nonce, publicKeyPEM: packet.dropFirst()))
            case 0x01 where method == .cachingSHA2 && packet.dropFirst().elementsEqual([3]):
                continue // The server knows the hash; its OK packet follows.
            case 0x01 where method == .cachingSHA2 && packet.dropFirst().elementsEqual([4]):
                isWaitingForKey = !isEncrypted
                try await channel.send(isEncrypted ? AuthenticationMethod.nulTerminated(credentials.password) : Self.requestPublicKey)
            default:
                throw DBError.protocolViolation("The server sent an unexpected packet while logging in.")
            }
        }
        throw DBError.protocolViolation("The server did not finish the login.")
    }

    private func explain(_ error: ServerError) -> any Error {
        let code = error.code ?? ""
        let reason = ServerErrorCode.authentication.contains(code) ? DBError.authentication(error.message) : .server(error)
        return database != nil && ServerErrorCode.unavailableDatabase.contains(code) ? UnavailableDatabase(reason: reason) : reason
    }
}
