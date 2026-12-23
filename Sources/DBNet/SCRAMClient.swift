import CommonCrypto
import CryptoKit
import DBCore
import Foundation

/// Client side of SCRAM (RFC 5802, RFC 7677), for PostgreSQL and MongoDB.
///
/// Call `clientFirstMessage`, `clientFinalMessage(serverFirst:)` and `verify(serverFinal:)` in that order. The server is only
/// authenticated once `isServerVerified` is true: a driver must not accept a login that skipped that step.
public struct SCRAMClient: Sendable {
    public enum Mechanism: String, Sendable, Hashable, CaseIterable {
        case sha1 = "SCRAM-SHA-1"
        case sha256 = "SCRAM-SHA-256"
    }

    /// Fewer make stolen exchanges cheap to crack (RFC 7677 sets this minimum); more would freeze the client.
    public static let iterationBounds = 4096...2_000_000

    public let mechanism: Mechanism
    public private(set) var isServerVerified = false
    /// The server proved that it knows the password, and that it is the other end of this TLS connection. With `ChannelBinding.require`,
    /// no login is good without this one.
    public var isChannelBound: Bool { if case .serverEndPoint = binding { isServerVerified } else { false } }
    /// How the server knows this mechanism.
    public var name: String { if case .serverEndPoint = binding { mechanism.rawValue + Self.boundSuffix } else { mechanism.rawValue } }

    private enum Step {
        case start, awaitingServerFirst, failed
        case awaitingServerFinal(serverSignature: Data)
    }

    static let boundSuffix = "-PLUS"
    private static let maximumMessageBytes = 16384
    private var step = Step.start
    private let binding: Binding
    private let nonce: String
    private let firstMessageBare: String
    private let password: Data

    /// - Parameters:
    ///   - username: Sent as given. PostgreSQL ignores it (it uses the one of the startup message) and MongoDB wants it unprepared.
    ///   - password: Prepared with SASLprep. For MongoDB with SHA-1, pass its hexadecimal MD5 digest.
    ///   - binding: See `ChannelBinding.choose`. Protocols without channel binding, as the one of MongoDB, leave the default.
    ///   - nonce: Printable ASCII without commas. Only tests pass one.
    public init(_ mechanism: Mechanism, username: String, password: String, binding: Binding = .unsupported, nonce: String = Self.randomNonce()) {
        self.mechanism = mechanism
        self.binding = binding
        self.nonce = nonce
        self.password = Data(SASLprep.prepare(password).utf8)
        let escaped = username.unicodeScalars.map { $0 == "=" ? "=3D" : $0 == "," ? "=2C" : String($0) }.joined()
        firstMessageBare = "n=\(escaped),r=\(nonce)"
    }

    public static func randomNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<18).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64EncodedString()
    }

    public mutating func clientFirstMessage() -> Data {
        step = .awaitingServerFirst
        return Data((binding.header + firstMessageBare).utf8)
    }

    /// Computes the proof. Slow on purpose (PBKDF2).
    public mutating func clientFinalMessage(serverFirst: Data) throws(DBError) -> Data {
        guard case .awaitingServerFirst = step else { throw outOfOrder }
        step = .failed
        let (message, attributes) = try Self.parse(serverFirst)
        // Extensions marked as mandatory come first, as `m=`; none is known.
        guard attributes.count >= 3, attributes[0].name == "r", attributes[1].name == "s", attributes[2].name == "i",
              let salt = Data(base64Encoded: attributes[1].value), !salt.isEmpty,
              let iterations = Int(attributes[2].value) else { throw Self.malformed }
        let combinedNonce = attributes[0].value
        guard combinedNonce.hasPrefix(nonce), combinedNonce.utf8.count > nonce.utf8.count else {
            throw .authentication("The server answered with a wrong SCRAM nonce.")
        }
        guard Self.iterationBounds.contains(iterations) else {
            throw .authentication("The server asked for \(iterations) SCRAM iterations; between \(Self.iterationBounds.lowerBound) "
                + "and \(Self.iterationBounds.upperBound) are accepted.")
        }

        let saltedPassword = try mechanism.pbkdf2(password: password, salt: salt, iterations: iterations)
        let clientKey = mechanism.hmac(key: saltedPassword, "Client Key")
        let finalWithoutProof = "c=\(binding.proof.base64EncodedString()),r=\(combinedNonce)"
        let authMessage = "\(firstMessageBare),\(message),\(finalWithoutProof)"
        let clientSignature = mechanism.hmac(key: mechanism.hash(clientKey), authMessage)
        let proof = Data(zip(clientKey, clientSignature).map { $0 ^ $1 })
        let serverKey = mechanism.hmac(key: saltedPassword, "Server Key")
        step = .awaitingServerFinal(serverSignature: mechanism.hmac(key: serverKey, authMessage))
        return Data("\(finalWithoutProof),p=\(proof.base64EncodedString())".utf8)
    }

    /// Throws unless the server proves that it knows the password too.
    public mutating func verify(serverFinal: Data) throws(DBError) {
        guard case .awaitingServerFinal(let expected) = step else { throw outOfOrder }
        step = .failed
        let (_, attributes) = try Self.parse(serverFinal)
        switch attributes.first?.name {
        case "e":
            throw .authentication("The server rejected the login: \(ServerText.clean(attributes[0].value, limit: 100)).")
        case "v":
            guard let signature = Data(base64Encoded: attributes[0].value), Self.isEqual(signature, expected) else {
                throw .authentication("The server could not prove its identity. It may be an impostor.")
            }
            isServerVerified = true
        default:
            throw Self.malformed
        }
    }

    private var outOfOrder: DBError { .protocolViolation("The server sent an authentication message out of order.") }
    private static let malformed = DBError.protocolViolation("The server sent a malformed SCRAM message.")

    private static func parse(_ data: Data) throws(DBError) -> (text: String, attributes: [(name: String, value: String)]) {
        guard data.count <= maximumMessageBytes, data.allSatisfy({ (0x20...0x7E).contains($0) }) else { throw malformed }
        let text = String(decoding: data, as: UTF8.self)
        var attributes: [(name: String, value: String)] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, pair[0].utf8.count == 1 else { throw malformed }
            attributes.append((String(pair[0]), String(pair[1])))
        }
        return (text, attributes)
    }

    /// Takes the same time wherever the first difference is.
    private static func isEqual(_ left: Data, _ right: Data) -> Bool {
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// Default printing would leak the password (CON-9).
extension SCRAMClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "SCRAMClient(\(name))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["mechanism": name]) }
}

private extension SCRAMClient.Mechanism {
    func hash(_ data: Data) -> Data {
        switch self {
        case .sha1: Data(Insecure.SHA1.hash(data: data))
        case .sha256: Data(SHA256.hash(data: data))
        }
    }

    func hmac(key: Data, _ message: String) -> Data {
        let key = SymmetricKey(data: key), message = Data(message.utf8)
        return switch self {
        case .sha1: Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
        }
    }

    func pbkdf2(password: Data, salt: Data, iterations: Int) throws(DBError) -> Data {
        let (algorithm, length) = switch self {
        case .sha1: (CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), Int(CC_SHA1_DIGEST_LENGTH))
        case .sha256: (CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), Int(CC_SHA256_DIGEST_LENGTH))
        }
        var derived = [UInt8](repeating: 0, count: length)
        // CommonCrypto rejects a null pointer even for an empty password.
        let characters = password.isEmpty ? [0] : password.map { CChar(bitPattern: $0) }
        let status = salt.withUnsafeBytes { (salt: UnsafeRawBufferPointer) in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), characters, password.count, salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 algorithm, UInt32(iterations), &derived, length)
        }
        guard status == kCCSuccess else { throw .authentication("The password could not be processed.") }
        return Data(derived)
    }
}
