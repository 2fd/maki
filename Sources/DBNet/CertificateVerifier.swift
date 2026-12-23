import DBCore
import Foundation
import Security

/// Decides whether the server certificate is acceptable for a TLS mode (ENG-1).
///
/// Public authorities are checked with the system TLS policy. With a custom CA the rules are those of OpenSSL, as every
/// database client applies them: Apple's extra rules for web servers (825 days at most, mandatory key usage) reject
/// the certificates that MySQL generates and those made by following the PostgreSQL manual.
struct CertificateVerifier: Sendable {
    /// As `caCertificatePath`, the authorities of macOS. It is a name of libpq (PG-2), not a file.
    static let systemAuthorities = "system"

    private enum Authorities {
        case system
        case file([Data])
        /// The ones of Amazon, which its databases use without saying it (PG-3).
        case amazon([Data])
    }

    private let checksChain: Bool
    /// Name to match, or `nil` when only the chain matters.
    private let serverName: String?
    private let authorities: Authorities

    /// - Parameter amazonAuthorities: Only replaced by tests.
    init(_ config: TLSConfig, serverName: String, amazonAuthorities: [Data] = AmazonAuthorities.certificates) throws(DBError) {
        checksChain = config.mode == .verifyCA || config.mode == .verifyFull
        self.serverName = config.mode == .verifyFull ? serverName : nil
        if config.mode == .verifyFull, serverName.isEmpty { throw .tls("A host name is required to verify the server certificate.") }
        let path = config.caCertificatePath ?? ""
        if path == Self.systemAuthorities {
            guard config.mode == .verifyFull else { throw Self.needsName }
            authorities = .system
        } else if checksChain, !path.isEmpty {
            let certificates = try PEMCertificates.load(path: path)
            // By what the file has, because each system and each tool has a copy of these somewhere.
            if config.mode == .verifyCA, try PublicAuthorities.include(anyOf: certificates) { throw Self.needsName }
            authorities = .file(certificates)
        } else if checksChain, AmazonDatabaseHost.isCovered(serverName) {
            authorities = .amazon(amazonAuthorities)
        } else {
            guard config.mode != .verifyCA else {
                throw AmazonDatabaseHost.needsOwnAuthority(serverName)
                    ? .tls("The certificates of Amazon for this region do not come with the app. Choose their CA certificate file.") : Self.needsName
            }
            authorities = .system
        }
    }

    /// Anybody can get a certificate of a public authority: without the name, it says nothing. The clients of PostgreSQL and MySQL refuse it too.
    static let needsName = DBError.tls("The CA certificates of the system only protect with the TLS mode verify-full. For verify-ca, choose the CA certificate of the server.")

    /// `nil` when the certificate is acceptable.
    func problem(with trust: SecTrust) -> DBError? {
        guard checksChain else { return nil }
        guard let leaf = Self.leafCertificate(of: trust) else { return .tls("The server did not present a certificate.") }
        switch authorities {
        case .system:
            return problem(withPublic: trust, leaf: leaf)?.error
        case .file(let certificates):
            return problem(with: trust, leaf: leaf, authorities: certificates)?.error
        case .amazon(let certificates):
            guard let problem = problem(with: trust, leaf: leaf, authorities: certificates) else { return nil }
            // RDS Proxy has a certificate of a public authority. Those are only enough with the name (verify-full).
            guard serverName != nil, problem.isUnknownAuthority else { return problem.error }
            guard SecTrustSetAnchorCertificates(trust, nil) == errSecSuccess, SecTrustSetAnchorCertificatesOnly(trust, false) == errSecSuccess,
                  SecTrustSetNetworkFetchAllowed(trust, true) == errSecSuccess else { return Self.unchecked.error }
            return self.problem(withPublic: trust, leaf: leaf)?.error
        }
    }

    private struct Problem {
        let error: DBError
        /// Another set of authorities could accept the certificate.
        var isUnknownAuthority = false
    }

    private static let unchecked = Problem(error: .tls("The server certificate could not be checked."))

    private func problem(withPublic trust: SecTrust, leaf: SecCertificate) -> Problem? {
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString?)) == errSecSuccess else { return Self.unchecked }
        return evaluate(trust, leaf: leaf)
    }

    static func leafCertificate(of trust: SecTrust) -> SecCertificate? {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
    }

    private func problem(with trust: SecTrust, leaf: SecCertificate, authorities: [Data]) -> Problem? {
        let anchors = authorities.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !anchors.isEmpty,
              SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess
        else { return Self.unchecked }
        if let problem = evaluate(trust, leaf: leaf) { return problem }
        let names = CertificateNames(leaf)
        guard names.allowsServerUse else { return Problem(error: .tls("The server certificate is not meant for servers.")) }
        if let serverName, !names.matches(serverName) { return Problem(error: .tls(Self.nameMismatch(serverName, names))) }
        return nil
    }

    private func evaluate(_ trust: SecTrust, leaf: SecCertificate) -> Problem? {
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) { return nil }
        let code = error.map { OSStatus(truncatingIfNeeded: CFErrorGetCode($0)) } ?? errSecNotTrusted
        return Problem(error: .tls(message(for: code, leaf: leaf)), isUnknownAuthority: code == errSecNotTrusted || code == errSecCreateChainFailed)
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
            return switch authorities {
            case .system: "The server certificate is not signed by an authority that this Mac trusts. Choose its CA certificate file."
            case .file: "The server certificate is not signed by the chosen CA certificate."
            case .amazon where serverName == nil: "The server certificate is not signed by the authorities of Amazon RDS. "
                + "If this is an RDS Proxy, use the TLS mode verify-full."
            case .amazon: "The server certificate is not signed by Amazon RDS nor by an authority that this Mac trusts. Choose its CA certificate file."
            }
        default:
            break
        }
        let reason = SecCopyErrorMessageString(code, nil) as String? ?? "error \(code)"
        if case .file = authorities { return "The server certificate was rejected: \(reason)" }
        return "macOS rejected the server certificate: \(reason) Choose its CA certificate file to use the standard checks."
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

    var isLoopback: Bool { bytes.count == 4 ? bytes[0] == 127 : bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1 }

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
