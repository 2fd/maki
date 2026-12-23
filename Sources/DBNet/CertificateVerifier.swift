import CryptoKit
import DBCore
import Foundation
import Security

/// Decides whether the server certificate is acceptable for a TLS mode (ENG-1).
///
/// Public authorities are checked with the system TLS policy. With a custom CA the rules are those of OpenSSL, as every
/// database client applies them: Apple's extra rules for web servers (825 days at most, mandatory key usage) reject
/// the certificates that MySQL generates and those made by following the PostgreSQL manual.
struct CertificateVerifier: Sendable {
    private let checksChain: Bool
    /// Name to match, or `nil` when only the chain matters.
    private let serverName: String?
    private let customAuthorities: [Data]?

    init(_ config: TLSConfig, serverName: String) throws(DBError) {
        checksChain = config.mode == .verifyCA || config.mode == .verifyFull
        self.serverName = config.mode == .verifyFull ? serverName : nil
        if config.mode == .verifyFull, serverName.isEmpty { throw .tls("A host name is required to verify the server certificate.") }
        if checksChain, let path = config.caCertificatePath, !path.isEmpty {
            customAuthorities = try PEMCertificates.load(path: path)
        } else {
            customAuthorities = nil
        }
    }

    /// `nil` when the certificate is acceptable.
    func problem(with trust: SecTrust) -> DBError? {
        guard checksChain else { return nil }
        guard let leaf = Self.leafCertificate(of: trust) else { return .tls("The server did not present a certificate.") }
        if let customAuthorities {
            return problem(with: trust, leaf: leaf, authorities: customAuthorities)
        }
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString?)) == errSecSuccess else {
            return .tls("The server certificate could not be checked.")
        }
        return evaluate(trust, leaf: leaf)
    }

    static func leafCertificate(of trust: SecTrust) -> SecCertificate? {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
    }

    static func fingerprint(of certificate: SecCertificate) -> Data {
        Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }

    private func problem(with trust: SecTrust, leaf: SecCertificate, authorities: [Data]) -> DBError? {
        let anchors = authorities.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !anchors.isEmpty,
              SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess
        else { return .tls("The server certificate could not be checked.") }
        if let problem = evaluate(trust, leaf: leaf) { return problem }
        let names = CertificateNames(leaf)
        guard names.allowsServerUse else { return .tls("The server certificate is not meant for servers.") }
        if let serverName, !names.matches(serverName) { return .tls(Self.nameMismatch(serverName, names)) }
        return nil
    }

    private func evaluate(_ trust: SecTrust, leaf: SecCertificate) -> DBError? {
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) { return nil }
        let code = error.map { OSStatus(truncatingIfNeeded: CFErrorGetCode($0)) } ?? errSecNotTrusted
        return .tls(message(for: code, leaf: leaf))
    }

    private func message(for code: OSStatus, leaf: SecCertificate) -> String {
        switch code {
        case errSecCertificateExpired:
            guard let date = SecCertificateCopyNotValidAfterDate(leaf) as Date?, date < .now else {
                return "A certificate that signs the server certificate has expired."
            }
            return "The server certificate expired on \(date.formatted(.iso8601.year().month().day()))."
        case errSecCertificateNotValidYet:
            return "The server certificate is not valid yet. Check the date of this Mac."
        case errSecCertificateRevoked:
            return "The server certificate was revoked."
        case errSecHostNameMismatch:
            if let serverName { return Self.nameMismatch(serverName, CertificateNames(leaf)) }
        case errSecNotTrusted, errSecCreateChainFailed:
            return customAuthorities == nil
                ? "The server certificate is not signed by an authority that this Mac trusts. Choose its CA certificate file."
                : "The server certificate is not signed by the chosen CA certificate."
        default:
            break
        }
        let reason = SecCopyErrorMessageString(code, nil) as String? ?? "error \(code)"
        return customAuthorities == nil
            ? "macOS rejected the server certificate: \(reason) Choose its CA certificate file to use the standard checks."
            : "The server certificate was rejected: \(reason)"
    }

    private static func nameMismatch(_ serverName: String, _ names: CertificateNames) -> String {
        let known = names.all.prefix(5).map { ServerText.clean($0, limit: 100) }.joined(separator: ", ")
        return "The server certificate is not valid for “\(serverName)”." + (known.isEmpty ? "" : " It is for \(known).")
    }
}

/// The names and purpose of a server certificate, with the matching rules of RFC 6125.
struct CertificateNames {
    private var hostNames: [String] = []
    private var addresses: [String] = []
    private(set) var allowsServerUse = true

    init(_ certificate: SecCertificate) {
        let keys = [kSecOIDSubjectAltName, kSecOIDExtendedKeyUsage] as CFArray
        let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: [String: Any]] ?? [:]
        for entry in values[kSecOIDSubjectAltName as String]?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? [] {
            guard let name = entry[kSecPropertyKeyValue as String] as? String else { continue }
            switch entry[kSecPropertyKeyLabel as String] as? String {
            case "DNS Name": hostNames.append(name)
            case "IP Address": addresses.append(name)
            default: break
            }
        }
        // Certificates made with a single `openssl req` command only have a common name; psql and mysql accept them too.
        if hostNames.isEmpty, addresses.isEmpty {
            var commonName: CFString?
            if SecCertificateCopyCommonName(certificate, &commonName) == errSecSuccess, let commonName {
                let name = commonName as String
                if IPAddress(name) == nil { hostNames.append(name) } else { addresses.append(name) }
            }
        }
        if let usage = values[kSecOIDExtendedKeyUsage as String] {
            let serverAuthentication = Data([0x2B, 6, 1, 5, 5, 7, 3, 1]), anyUsage = Data([0x55, 0x1D, 0x25, 0])
            let purposes = usage[kSecPropertyKeyValue as String] as? [Data] ?? []
            allowsServerUse = purposes.contains(serverAuthentication) || purposes.contains(anyUsage)
        }
    }

    var all: [String] { hostNames + addresses }

    func matches(_ serverName: String) -> Bool {
        if let address = IPAddress(serverName) {
            return addresses.contains { IPAddress($0) == address }
        }
        let name = Self.normalized(serverName)
        guard !name.isEmpty else { return false }
        return hostNames.contains { Self.matches(pattern: Self.normalized($0), name: name) }
    }

    private static func normalized(_ name: String) -> String {
        let lowered = name.lowercased()
        return lowered.hasSuffix(".") ? String(lowered.dropLast()) : lowered
    }

    /// `*` stands for the whole first label only, and never for a top or second level domain (`*.com`).
    private static func matches(pattern: String, name: String) -> Bool {
        guard pattern.hasPrefix("*.") else { return !pattern.contains("*") && pattern == name }
        let suffix = pattern.dropFirst()
        guard suffix.count(where: { $0 == "." }) >= 2, !suffix.contains("*"), let dot = name.firstIndex(of: "."), dot > name.startIndex
        else { return false }
        return name[dot...] == suffix
    }
}

/// An IP address by value, so that the different spellings of an IPv6 address compare equal.
struct IPAddress: Equatable {
    private let bytes: [UInt8]

    init?(_ text: String) {
        var text = text
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
    }
}

enum PEMCertificates {
    private static let maximumFileSize = 8 << 20

    /// Reads one or several certificates as DER.
    static func load(path: String) throws(DBError) -> [Data] {
        let path = (path as NSString).expandingTildeInPath
        let name = (path as NSString).lastPathComponent
        var status = stat()
        guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= maximumFileSize,
              let data = FileManager.default.contents(atPath: path)
        else { throw .tls("The CA certificate file “\(name)” could not be read.") }
        let certificates = parse(String(decoding: data, as: UTF8.self))
        guard !certificates.isEmpty else { throw .tls("The file “\(name)” has no valid PEM certificates.") }
        return certificates
    }

    /// Skips blocks that are not certificates.
    static func parse(_ text: String) -> [Data] {
        text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
            guard let end = block.range(of: "-----END CERTIFICATE-----"),
                  let der = Data(base64Encoded: String(block[..<end.lowerBound]), options: .ignoreUnknownCharacters),
                  SecCertificateCreateWithData(nil, der as CFData) != nil
            else { return nil }
            return der
        }
    }
}
