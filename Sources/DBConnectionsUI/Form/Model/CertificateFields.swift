import DBCore
import Foundation
import Security

/// The certificate that the user chose for a server that asks for one (PG-1). It can come in one file or in two.
struct CertificateFields: Hashable, Redacted {
    /// What a certificate says about itself. Nobody checked it.
    struct Summary: Hashable {
        var name: String
        var expiration: Date?
    }

    var passphrase = ""
    private(set) var summary: Summary?
    private var format = ClientIdentity.Format.pem
    /// With the key too, when it came in the same file.
    private var certificate: Data?
    private var key: Data?
    private var hasKey = false
    private(set) var isEncrypted = false

    var description: String { "client certificate" }

    init() {}

    init(_ identity: ClientIdentity?) {
        guard let identity else { return }
        (format, certificate, key, passphrase) = (identity.format, identity.certificate, identity.privateKey, identity.passphrase ?? "")
        let contents = [identity.certificate, identity.privateKey].compactMap(\.self).map(CertificateFile.init)
        summary = contents.lazy.compactMap(\.summary).first
        // What a connection stores is complete, also if this version cannot read it.
        hasKey = true
        isEncrypted = format == .pkcs12 || !passphrase.isEmpty || contents.contains(where: \.isEncrypted)
    }

    var isEmpty: Bool { certificate == nil && key == nil }

    /// `nil` while something is missing.
    var identity: ClientIdentity? {
        guard let certificate, hasKey else { return nil }
        return ClientIdentity(format: format, certificate: certificate, privateKey: key, passphrase: isEncrypted ? nonEmpty(passphrase) : nil)
    }

    /// What it is, for the form. A PKCS#12 file cannot say more without its passphrase.
    var title: String {
        if let summary { return summary.name }
        return format == .pkcs12 ? "PKCS#12 file" : certificate == nil ? "Private key" : "Certificate"
    }

    var problem: String? {
        if isEmpty { return nil }
        if certificate == nil { return "Choose the certificate of this key too." }
        return hasKey ? nil : "Choose the private key of this certificate too."
    }

    var problemOfPassphrase: String? {
        if format == .pem, isEncrypted, passphrase.isEmpty, !isEmpty { return "The key is encrypted. Type its passphrase." }
        return LoginFields.zeroByte(in: passphrase)
    }

    /// Adds the files to what is still incomplete, or starts again. Throws a message for the user, and then changes nothing.
    mutating func add(_ files: [Data]) throws(DBError) {
        var next = identity == nil ? self : CertificateFields()
        for data in files {
            let file = CertificateFile(data)
            switch file.kind {
            case .pkcs12:
                next = CertificateFields()
                (next.format, next.certificate, next.hasKey, next.isEncrypted) = (.pkcs12, data, true, true)
            case .certificate:
                // A key that came with another certificate is not of this one.
                if file.hasKey || next.certificate != nil && next.key == nil && next.hasKey { next = CertificateFields() }
                (next.format, next.certificate, next.summary) = (.pem, data, file.summary)
                if file.hasKey { (next.hasKey, next.isEncrypted) = (true, file.isEncrypted) }
            case .key:
                (next.format, next.key, next.hasKey, next.isEncrypted) = (.pem, data, true, file.isEncrypted)
            case nil:
                throw .syntax(message: "This is not a certificate or a private key. Use a PEM file, or a PKCS#12 file (.p12 or .pfx).", position: nil)
            }
        }
        self = next
    }
}

/// What a file with certificates or keys has, told by its content and not by its name.
private struct CertificateFile {
    enum Kind { case certificate, key, pkcs12 }

    private(set) var kind: Kind?
    private(set) var hasKey = false
    private(set) var isEncrypted = false
    private(set) var summary: CertificateFields.Summary?

    init(_ data: Data) {
        guard data.count <= FileContent.maximumSize else { return }
        // Binary files start with a sequence of DER.
        if data.first == 0x30 { readBinary(data) } else { readText(String(decoding: data, as: UTF8.self)) }
    }

    private mutating func readText(_ text: String) {
        var label: Substring?, body = ""
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("-----BEGIN "), let end = line.dropFirst(11).range(of: "-----") {
                (label, body) = (line.dropFirst(11)[..<end.lowerBound], "")
            } else if line.hasPrefix("-----END ") {
                if label?.hasSuffix("CERTIFICATE") == true {
                    kind = .certificate
                    if summary == nil { summary = Self.summary(of: Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data()) }
                } else if label?.hasSuffix("PRIVATE KEY") == true {
                    hasKey = true
                    isEncrypted = isEncrypted || label?.hasPrefix("ENCRYPTED") == true
                    kind = kind ?? .key
                }
                label = nil
            } else if line.hasPrefix("Proc-Type:"), line.contains("ENCRYPTED") {
                isEncrypted = true
            } else if label?.hasSuffix("CERTIFICATE") == true, summary == nil {
                body += line
            }
        }
    }

    private mutating func readBinary(_ data: Data) {
        if let summary = Self.summary(of: data) {
            (kind, self.summary) = (.certificate, summary)
            return
        }
        // The version comes first: 3 is only for PKCS#12. An encrypted key has none.
        let header = Array(data.prefix(12)), length = header.count > 1 && header[1] & 0x80 != 0 ? Int(header[1] & 0x7F) : 0
        let content = header.dropFirst(2 + length)
        guard let tag = content.first else { return }
        if tag == 0x02 {
            let version = content.dropFirst(2).first
            (kind, hasKey) = version == 3 ? (.pkcs12, true) : version == 0 || version == 1 ? (.key, true) : (nil, false)
        } else if tag == 0x30 {
            (kind, hasKey, isEncrypted) = (.key, true, true)
        }
    }

    private static func summary(of data: Data) -> CertificateFields.Summary? {
        guard let certificate = SecCertificateCreateWithData(nil, data as CFData) else { return nil }
        let name = displayable(SecCertificateCopySubjectSummary(certificate) as String? ?? "", limit: 120)
        return CertificateFields.Summary(name: name.isEmpty ? "Certificate" : name, expiration: SecCertificateCopyNotValidAfterDate(certificate) as Date?)
    }
}
