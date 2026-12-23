import CommonCrypto
import CryptoKit
import DBCore
import Foundation
import Security

/// Reads private keys as `openssl`, Google and the consoles of the clouds write them, in memory. macOS by itself only takes the inner part
/// of an RSA key, and one of elliptic curves in a form that no file has.
enum PrivateKey {
    private static let maximumSize = 1 << 20

    /// - Parameter data: PEM, where other blocks are skipped, or DER.
    static func load(_ data: Data, passphrase: String?) throws(DBError) -> SecKey {
        guard data.count <= maximumSize else { throw unreadable }
        guard data.first != DERReader.Tag.sequence else { return try key(fromAny: data, passphrase) }
        guard let block = PEMBlock.all(in: data).first(where: { $0.label.hasSuffix("PRIVATE KEY") }) else {
            throw .tls("There is no private key. It starts with “-----BEGIN PRIVATE KEY-----”, or with the same and the name of an algorithm.")
        }
        if block.headers["Proc-Type"]?.contains("ENCRYPTED") == true {
            let content = try decryptOld(block, passphrase)
            return try reading(decrypted: content) { content throws(DBError) in try key(fromAny: content, nil) }
        }
        return try key(fromAny: block.content, passphrase)
    }

    private static let unreadable = DBError.tls("The private key could not be read.")
    private static let wrongPassphrase = DBError.tls("The passphrase of the private key is not right.")
    private static let missingPassphrase = DBError.tls("The private key is encrypted. Write its passphrase.")

    /// By its structure and not by the label, which some tools write wrong.
    private static func key(fromAny content: Data, _ passphrase: String?) throws(DBError) -> SecKey {
        var reader = DERReader(content)
        guard var fields = reader.sequence() else { throw unreadable }
        // Encrypted PKCS#8 is the only one that does not start with a version.
        guard fields.nextTag == DERReader.Tag.integer else {
            let content = try decrypt(&fields, passphrase)
            return try reading(decrypted: content) { content throws(DBError) in try key(fromAny: content, nil) }
        }
        guard fields.integer() != nil else { throw unreadable }
        switch fields.nextTag {
        case DERReader.Tag.sequence: return try key(fromPKCS8: &fields)
        case DERReader.Tag.octetString: return try ellipticKey(&fields, curve: nil)
        case DERReader.Tag.integer: return try key(rsa: content)
        default: throw unreadable
        }
    }

    /// One time in 256, a wrong passphrase gives a right padding, and what follows makes no sense.
    private static func reading(decrypted content: Data, _ read: (Data) throws(DBError) -> SecKey) throws(DBError) -> SecKey {
        do { return try read(content) } catch { throw error == unreadable ? wrongPassphrase : error }
    }

    private static func key(fromPKCS8 fields: inout DERReader) throws(DBError) -> SecKey {
        guard var algorithm = fields.sequence(), let name = algorithm.objectIdentifier(), let content = fields.octets() else { throw unreadable }
        switch name {
        case "1.2.840.113549.1.1.1": return try key(rsa: content)
        case "1.2.840.10045.2.1":
            var reader = DERReader(content)
            guard var inner = reader.sequence(), inner.integer() != nil else { throw unreadable }
            return try ellipticKey(&inner, curve: algorithm.objectIdentifier())
        case "1.3.101.112", "1.3.101.113": throw .tls("Keys of the type Ed25519 and Ed448 cannot be used for TLS on this Mac. Use an RSA or a P-256 key.")
        default: throw .tls("The private key has a type that cannot be used for TLS on this Mac. Use an RSA or a P-256 key.")
        }
    }

    private static func key(rsa content: Data) throws(DBError) -> SecKey { try key(content, kSecAttrKeyTypeRSA) }

    /// What follows the version in an `ECPrivateKey` (RFC 5915). Its public part is optional, and macOS needs it.
    private static func ellipticKey(_ fields: inout DERReader, curve: String?) throws(DBError) -> SecKey {
        guard let secret = fields.octets() else { throw unreadable }
        var parameters = fields.element(DERReader.Tag.context(0))
        let representation: Data? = switch parameters?.objectIdentifier() ?? curve {
        case "1.2.840.10045.3.1.7": padded(secret, 32).flatMap { try? P256.Signing.PrivateKey(rawRepresentation: $0).x963Representation }
        case "1.3.132.0.34": padded(secret, 48).flatMap { try? P384.Signing.PrivateKey(rawRepresentation: $0).x963Representation }
        case "1.3.132.0.35": padded(secret, 66).flatMap { try? P521.Signing.PrivateKey(rawRepresentation: $0).x963Representation }
        case nil: throw unreadable
        default: throw .tls("The private key uses a curve that this Mac does not support. Use P-256 or P-384.")
        }
        guard let representation else { throw unreadable }
        return try key(representation, kSecAttrKeyTypeECSECPrimeRandom)
    }

    private static func padded(_ secret: Data, _ length: Int) -> Data? {
        let digits = secret.drop { $0 == 0 }
        return digits.count <= length ? Data(count: length - digits.count) + digits : nil
    }

    private static func key(_ representation: Data, _ type: CFString) throws(DBError) -> SecKey {
        let attributes = [kSecAttrKeyType: type, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let key = SecKeyCreateWithData(representation as CFData, attributes, nil) else { throw unreadable }
        return key
    }

    // MARK: Encrypted keys

    /// PBES2 of PKCS#5, which is what `openssl` writes by default since 2016.
    private static func decrypt(_ fields: inout DERReader, _ passphrase: String?) throws(DBError) -> Data {
        guard var algorithm = fields.sequence(), let scheme = algorithm.objectIdentifier(), let content = fields.octets() else { throw unreadable }
        guard scheme == "1.2.840.113549.1.5.13" else { throw unsupportedEncryption }
        guard var parameters = algorithm.sequence(), var derivation = parameters.sequence(), var cipher = parameters.sequence(),
              let function = derivation.objectIdentifier(), let cipherName = cipher.objectIdentifier() else { throw unreadable }
        guard function == "1.2.840.113549.1.5.12", let cipherKind = Cipher(objectIdentifier: cipherName) else { throw unsupportedEncryption }
        guard var settings = derivation.sequence(), let salt = settings.octets(), let iterations = settings.integer(), iterations > 0,
              let vector = cipher.octets(), vector.count == cipherKind.blockSize else { throw unreadable }
        // A file made to freeze the app would ask for more.
        guard iterations <= 10_000_000 else { throw .tls("The private key asks for too much work to decrypt it.") }
        if settings.nextTag == DERReader.Tag.integer { _ = settings.integer() }
        guard let hash = pseudoRandomFunction(settings.sequence().flatMap { settings in var settings = settings; return settings.objectIdentifier() }) else {
            throw unsupportedEncryption
        }
        guard let passphrase, !passphrase.isEmpty else { throw missingPassphrase }
        var key = [UInt8](repeating: 0, count: cipherKind.keySize)
        let status = Array(passphrase.utf8).withUnsafeBytes { characters in
            salt.withUnsafeBytes { salt in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), characters.bindMemory(to: CChar.self).baseAddress, characters.count,
                                     salt.bindMemory(to: UInt8.self).baseAddress, salt.count, hash, UInt32(iterations), &key, key.count)
            }
        }
        guard status == kCCSuccess, let result = cipherKind.decrypt(content, key: key, vector: vector) else { throw wrongPassphrase }
        return result
    }

    private static func pseudoRandomFunction(_ name: String?) -> CCPseudoRandomAlgorithm? {
        switch name {
        case nil, "1.2.840.113549.2.7": CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
        case "1.2.840.113549.2.9": CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
        case "1.2.840.113549.2.10": CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA384)
        case "1.2.840.113549.2.11": CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
        default: nil
        }
    }

    /// `DEK-Info: AES-256-CBC,<vector>`, of `openssl rsa` in its old versions and in the one of macOS.
    private static func decryptOld(_ block: PEMBlock, _ passphrase: String?) throws(DBError) -> Data {
        let info = (block.headers["DEK-Info"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard info.count == 2, let vector = Data(hexadecimal: info[1]) else { throw unreadable }
        guard let cipher = Cipher(name: info[0]) else { throw unsupportedEncryption }
        guard vector.count == cipher.blockSize else { throw unreadable }
        guard let passphrase, !passphrase.isEmpty else { throw missingPassphrase }
        var key = Data(), last = Data()
        while key.count < cipher.keySize {
            last = Data(Insecure.MD5.hash(data: last + Data(passphrase.utf8) + vector.prefix(8)))
            key += last
        }
        guard let result = cipher.decrypt(block.content, key: Array(key.prefix(cipher.keySize)), vector: vector) else { throw wrongPassphrase }
        return result
    }

    private static let unsupportedEncryption = DBError.tls("The private key is encrypted in a way that is not supported. "
        + "Convert it with “openssl pkcs8 -topk8 -v2 aes-256-cbc”.")
}

private struct Cipher {
    let algorithm: Int, keySize: Int
    var blockSize: Int { algorithm == kCCAlgorithmAES ? kCCBlockSizeAES128 : kCCBlockSize3DES }

    init?(name: String) {
        switch name.uppercased() {
        case "AES-128-CBC": self.init(kCCAlgorithmAES, kCCKeySizeAES128)
        case "AES-192-CBC": self.init(kCCAlgorithmAES, kCCKeySizeAES192)
        case "AES-256-CBC": self.init(kCCAlgorithmAES, kCCKeySizeAES256)
        case "DES-EDE3-CBC": self.init(kCCAlgorithm3DES, kCCKeySize3DES)
        default: return nil
        }
    }

    init?(objectIdentifier: String) {
        switch objectIdentifier {
        case "2.16.840.1.101.3.4.1.2": self.init(name: "AES-128-CBC")
        case "2.16.840.1.101.3.4.1.22": self.init(name: "AES-192-CBC")
        case "2.16.840.1.101.3.4.1.42": self.init(name: "AES-256-CBC")
        case "1.2.840.113549.3.7": self.init(name: "DES-EDE3-CBC")
        default: return nil
        }
    }

    private init(_ algorithm: Int, _ keySize: Int) { (self.algorithm, self.keySize) = (algorithm, keySize) }

    /// `nil` when the padding is wrong.
    func decrypt(_ data: Data, key: [UInt8], vector: Data) -> Data? {
        var result = [UInt8](repeating: 0, count: data.count + blockSize), length = 0
        let status = data.withUnsafeBytes { data in
            vector.withUnsafeBytes { vector in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(algorithm), CCOptions(kCCOptionPKCS7Padding), key, key.count, vector.baseAddress,
                        data.baseAddress, data.count, &result, result.count, &length)
            }
        }
        return status == kCCSuccess ? Data(result.prefix(length)) : nil
    }
}

private extension Data {
    init?(hexadecimal text: String) {
        let digits = text.compactMap(\.hexDigitValue)
        guard digits.count == text.count, digits.count.isMultiple(of: 2) else { return nil }
        self.init(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
    }
}
