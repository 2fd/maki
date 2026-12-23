import CommonCrypto
import CryptoKit
import DBCore
import Foundation

/// Whether a login has to be tied to its TLS connection, with the names of `channel_binding` in libpq (PG-2).
///
/// It detects an impostor in the middle even if TLS did not check the certificate: what the server answers only fits the certificate
/// that this side saw.
public enum ChannelBinding: String, Sendable, Hashable, CaseIterable {
    case disable, prefer, require

    /// What to give to `SCRAMClient`, whose `name` is then the mechanism to ask for.
    ///
    /// With `require`, a driver must also refuse every login that is not SCRAM and any that ends without `SCRAMClient.isChannelBound`: a
    /// server that lies can say that it needs no password.
    /// - Parameter offered: The mechanisms of the server.
    /// - Throws: `DBError.authentication` when the login would be less safe than what was asked for.
    public func choose(_ mechanism: SCRAMClient.Mechanism = .sha256, offered: [String], over stream: ByteStream) throws(DBError) -> SCRAMClient.Binding {
        try choose(mechanism, offered: offered, isEncrypted: stream.isEncrypted, serverEndPoint: stream.serverEndPoint)
    }

    func choose(_ mechanism: SCRAMClient.Mechanism, offered: [String], isEncrypted: Bool, serverEndPoint: Data?) throws(DBError) -> SCRAMClient.Binding {
        let isOffered = offered.contains(mechanism.rawValue + SCRAMClient.boundSuffix)
        guard self != .disable else { return .unsupported }
        guard isEncrypted else {
            if self == .require { throw .authentication("Channel binding is required, and this connection has no TLS. The password was not sent.") }
            // The server only offers it over TLS: somebody between the two has it, and this side does not.
            guard !isOffered else {
                throw .authentication("The server says that this connection has TLS, and it does not. Somebody may be between the two.")
            }
            return .unsupported
        }
        guard isOffered else {
            guard self == .prefer else {
                throw .authentication("Channel binding is required, and the server does not offer it. The password was not sent. "
                    + "A connection pooler may be in front of the server.")
            }
            return .notOffered
        }
        // Going on without it would let an impostor choose a certificate that turns the protection off.
        guard let serverEndPoint else {
            throw .authentication("The certificate of the server is signed in a way that channel binding does not define. The password was not sent.")
        }
        return .serverEndPoint(serverEndPoint)
    }
}

extension SCRAMClient {
    public enum Binding: Sendable, Hashable {
        /// This side does not do it.
        case unsupported
        /// This side does, and the server did not offer it. A server that did notices that somebody in the middle hid the offer.
        case notOffered
        /// `tls-server-end-point` (RFC 5929): the hash of the certificate of the server.
        case serverEndPoint(Data)

        var header: String {
            switch self {
            case .unsupported: "n,,"
            case .notOffered: "y,,"
            case .serverEndPoint: "p=tls-server-end-point,,"
            }
        }

        /// Goes with the proof of the password, so nobody can change it on the way.
        var proof: Data {
            if case .serverEndPoint(let hash) = self { Data(header.utf8) + hash } else { Data(header.utf8) }
        }
    }
}

/// `tls-server-end-point` (RFC 5929, section 4.1).
enum ServerEndPoint {
    /// The hash is the one of the signature of the certificate, except that MD5 and SHA-1 become SHA-256. `nil` when the signature has none.
    static func hash(ofCertificate certificate: Data) -> Data? {
        var reader = DERReader(certificate)
        guard var fields = reader.sequence(), fields.sequence() != nil, var algorithm = fields.sequence(),
              let name = algorithm.objectIdentifier() else { return nil }
        switch name == "1.2.840.113549.1.1.10" ? hashOfPSS(&algorithm) : name {
        // MD5 and SHA-1: with RSA, with ECDSA, and alone in the parameters of RSASSA-PSS. After them, SHA-256.
        case "1.2.840.113549.1.1.4", "1.2.840.113549.1.1.5", "1.2.840.10045.4.1", "1.3.14.3.2.26",
             "1.2.840.113549.1.1.11", "1.2.840.10045.4.3.2", "2.16.840.1.101.3.4.2.1": return Data(SHA256.hash(data: certificate))
        case "1.2.840.113549.1.1.14", "1.2.840.10045.4.3.1", "2.16.840.1.101.3.4.2.4": return sha224(certificate)
        case "1.2.840.113549.1.1.12", "1.2.840.10045.4.3.3", "2.16.840.1.101.3.4.2.2": return Data(SHA384.hash(data: certificate))
        case "1.2.840.113549.1.1.13", "1.2.840.10045.4.3.4", "2.16.840.1.101.3.4.2.3": return Data(SHA512.hash(data: certificate))
        default: return nil
        }
    }

    private static func sha224(_ data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA224($0.baseAddress, CC_LONG($0.count), &hash) }
        return Data(hash)
    }

    /// `nil` when it cannot be read. Without parameters it is SHA-1.
    private static func hashOfPSS(_ algorithm: inout DERReader) -> String? {
        guard var parameters = algorithm.sequence() else { return nil }
        guard parameters.nextTag == DERReader.Tag.context(0) else { return "1.3.14.3.2.26" }
        var wrapper = parameters.element(DERReader.Tag.context(0))
        var hash = wrapper?.sequence()
        return hash?.objectIdentifier()
    }
}
