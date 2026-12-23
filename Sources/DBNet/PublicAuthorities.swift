import DBCore
import Foundation
import Security

/// The authorities that sign for everybody, as macOS has them.
enum PublicAuthorities {
    /// Whether one of `certificates` is of a public authority, or of one that a public authority signs. Whoever trusts it without looking at the name trusts
    /// everybody who has a domain.
    /// - Parameter certificates: As DER.
    /// - Throws: when macOS does not say which ones they are.
    static func include(anyOf certificates: [Data]) throws(DBError) -> Bool {
        guard let known = Self.known else { throw .tls("macOS did not say which certificates are public, so the CA certificate file could not be checked.") }
        let certificates = certificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        // The same authority can have several certificates, all of them with its key.
        if certificates.contains(where: { key(of: $0).map(known.keys.contains) ?? false }) { return true }
        return certificates.contains { !isSelfSigned($0) && isSigned($0, by: known.roots) }
    }

    private struct Known: @unchecked Sendable {
        /// Nothing changes them.
        let roots: CFArray
        let keys: Set<Data>
    }

    /// Without the ones that somebody installed in this Mac, which can be of a company.
    private static let known: Known? = {
        var roots: CFArray?
        guard SecTrustCopyAnchorCertificates(&roots) == errSecSuccess, let roots, let certificates = roots as? [SecCertificate], !certificates.isEmpty else { return nil }
        return Known(roots: roots, keys: Set(certificates.compactMap(key)))
    }()

    private static func key(of certificate: SecCertificate) -> Data? { SecCertificateCopyKey(certificate).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? } }

    private static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        SecCertificateCopyNormalizedIssuerSequence(certificate) as Data? == SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?
    }

    /// Without the network: nothing here is urgent enough to wait for it.
    private static func isSigned(_ certificate: SecCertificate, by roots: CFArray) -> Bool {
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust,
              SecTrustSetAnchorCertificates(trust, roots) == errSecSuccess, SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }
}
