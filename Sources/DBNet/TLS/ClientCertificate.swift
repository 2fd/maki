import DBCore
import Foundation
import Security

/// The certificate and the key that this Mac shows to a server (PG-1). They stay in memory: nothing is written in a keychain.
/// `SecIdentity` never changes, although macOS does not declare it.
struct ClientCertificate: @unchecked Sendable {
    let credential: URLCredential
    private let identity: SecIdentity
    /// Of the authorities between the one of the client and the root, for servers that do not have them.
    private let issuers: [SecCertificate]

    /// Away from the threads of Swift, because an encrypted key takes time on purpose.
    static func load(_ source: ClientIdentity) async throws -> ClientCertificate {
        let result = OneShot<ClientCertificate>()
        DispatchQueue.global(qos: .userInitiated).async {
            do throws(DBError) {
                result.resolve(.success(try ClientCertificate(source)))
            } catch {
                result.resolve(.failure(error))
            }
        }
        // A PKCS#12 file can ask for any amount of work, and macOS does all of it.
        return try await withTimeout(.seconds(30), "The client certificate takes too long to open.") { try await result.value() }
    }

    private init(_ source: ClientIdentity) throws(DBError) {
        (identity, issuers) = switch source.format {
        case .pem: try Self.pem(source)
        case .pkcs12: try Self.pkcs12(source)
        }
        // An empty list stops the process inside of macOS.
        credential = URLCredential(identity: identity, certificates: issuers.isEmpty ? nil : issuers, persistence: .none)
    }

    func apply(to options: sec_protocol_options_t) throws(DBError) {
        guard let identity = issuers.isEmpty ? sec_identity_create(identity) : sec_identity_create_with_certificates(identity, issuers as CFArray) else {
            throw .tls("The client certificate cannot be used on this Mac.")
        }
        sec_protocol_options_set_local_identity(options, identity)
    }

    private static func pem(_ source: ClientIdentity) throws(DBError) -> (SecIdentity, [SecCertificate]) {
        // One alone can also be in DER.
        let encoded = source.certificate.first == DERReader.Tag.sequence ? [source.certificate]
            : PEMBlock.all(in: source.certificate).filter { ["CERTIFICATE", "TRUSTED CERTIFICATE", "X509 CERTIFICATE"].contains($0.label) }.map(\.content)
        let certificates = encoded.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !certificates.isEmpty else { throw .tls("There is no client certificate in the file. It starts with “-----BEGIN CERTIFICATE-----”.") }
        let key = try PrivateKey.load(source.privateKey ?? source.certificate, passphrase: source.passphrase)
        // The one of the client comes first almost always, but some files have them the other way around.
        guard let index = certificates.firstIndex(where: { isPair($0, key) }), let identity = SecIdentityCreate(nil, certificates[index], key) else {
            throw .tls("The private key is not the one of the client certificate.")
        }
        return (identity, certificates.indices.filter { $0 != index }.map { certificates[$0] })
    }

    private static func isPair(_ certificate: SecCertificate, _ key: SecKey) -> Bool {
        guard let ours = SecKeyCopyPublicKey(key).flatMap({ SecKeyCopyExternalRepresentation($0, nil) }),
              let theirs = SecCertificateCopyKey(certificate).flatMap({ SecKeyCopyExternalRepresentation($0, nil) }) else { return false }
        return ours == theirs
    }

    private static func pkcs12(_ source: ClientIdentity) throws(DBError) -> (SecIdentity, [SecCertificate]) {
        let passphrase = source.passphrase ?? ""
        var (status, items) = open(source.certificate, passphrase)
        // The `openssl` of macOS takes every byte of the passphrase for a character.
        if isWrongPassphrase(status), !passphrase.utf8.allSatisfy({ $0 < 0x80 }) {
            (status, items) = open(source.certificate, String(String.UnicodeScalarView(passphrase.utf8.map { Unicode.Scalar($0) })))
        }
        switch status {
        case errSecSuccess: break
        case _ where isWrongPassphrase(status):
            throw .tls(source.passphrase?.isEmpty == false ? "The passphrase of the client certificate is not right."
                : "The client certificate is encrypted. Write its passphrase.")
        default:
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            throw .tls("The client certificate is not a PKCS#12 file that this Mac can read: \(reason)")
        }
        guard let entry = items.first(where: { $0[kSecImportItemIdentity as String] != nil }), let value = entry[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID() else { throw .tls("The PKCS#12 file has no certificate with its private key.") }
        let identity = value as! SecIdentity
        var own: SecCertificate?
        SecIdentityCopyCertificate(identity, &own)
        let chain = entry[kSecImportItemCertChain as String] as? [SecCertificate] ?? []
        return (identity, chain.filter { $0 != own })
    }

    private static func open(_ file: Data, _ passphrase: String) -> (status: OSStatus, items: [[String: Any]]) {
        var items: CFArray?
        let options = [kSecImportExportPassphrase: passphrase, kSecImportToMemoryOnly: true] as CFDictionary
        let status = SecPKCS12Import(file as CFData, options, &items)
        return (status, items as? [[String: Any]] ?? [])
    }

    private static func isWrongPassphrase(_ status: OSStatus) -> Bool {
        [errSecAuthFailed, errSecPkcs12VerifyFailure, errSecPassphraseRequired].contains(status)
    }
}
