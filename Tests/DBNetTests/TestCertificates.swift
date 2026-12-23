import Foundation
import Security

/// Certificates made with the system `openssl` for each test run.
struct TestCertificates: Sendable {
    enum Leaf: String, CaseIterable { case valid, wrongHost, tenYears, commonNameOnly, clientOnly, expired, amazon }

    static let shared: Result<TestCertificates, any Error> = Result {
        let certificates = try TestCertificates()
        atexit { if case .success(let made) = TestCertificates.shared { try? FileManager.default.removeItem(at: made.directory) } }
        return certificates
    }
    static let host = "db.example.com"
    static let amazonHost = "shop.c7tj4example.us-east-1.rds.amazonaws.com"
    /// Of every encrypted file of a client.
    static let passphrase = "pass phrase, ñ"

    let directory: URL
    var authority: String { path("ca.pem") }
    func path(_ name: String) -> String { directory.appending(path: name).path(percentEncoded: false) }

    private init() throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        directory = (base ?? FileManager.default.temporaryDirectory).appending(path: "dbnet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = """
        [ca]
        default_ca = main
        [main]
        database = index.txt
        serial = serial
        new_certs_dir = .
        certificate = ca.pem
        private_key = ca.key
        default_md = sha256
        policy = policy
        [policy]
        commonName = supplied
        [valid]
        subjectAltName = DNS:\(Self.host), DNS:*.cluster.example.com, IP:127.0.0.1, IP:::1
        extendedKeyUsage = serverAuth
        [wrongHost]
        subjectAltName = DNS:other.example.com
        extendedKeyUsage = serverAuth
        [tenYears]
        subjectAltName = DNS:\(Self.host)
        [commonNameOnly]
        basicConstraints = CA:FALSE
        [clientOnly]
        subjectAltName = DNS:\(Self.host)
        extendedKeyUsage = clientAuth
        [expired]
        subjectAltName = DNS:\(Self.host)
        extendedKeyUsage = serverAuth
        [amazon]
        subjectAltName = DNS:\(Self.amazonHost)
        extendedKeyUsage = serverAuth
        [authority]
        basicConstraints = critical, CA:TRUE
        keyUsage = critical, keyCertSign
        """
        try Data(configuration.utf8).write(to: directory.appending(path: "ca.cnf"))
        try Data().write(to: directory.appending(path: "index.txt"))
        try Data(Self.passphrase.utf8).write(to: directory.appending(path: "pass.txt"))
        try Data("1000".utf8).write(to: directory.appending(path: "serial"))
        let newRequest = "openssl req -newkey rsa:2048 -nodes"
        var script = """
        set -e
        \(newRequest) -x509 -keyout ca.key -out ca.pem -days 3650 -subj '/CN=Test authority'
        \(newRequest) -x509 -keyout stranger.key -out stranger.pem -days 3650 -subj '/CN=Another authority'
        \(newRequest) -keyout leaf.key -out leaf.csr -subj '/CN=\(Self.host)'
        openssl req -new -x509 -key leaf.key -out selfSigned.pem -days 3650 -subj '/CN=\(Self.host)'
        openssl req -new -x509 -key leaf.key -out selfSignedAddress.pem -days 3650 -subj "/CN=127.0.0.1"
        cat stranger.pem ca.pem > bundle.pem

        """
        for leaf in Leaf.allCases {
            let end = switch leaf {
            case .expired: "20250601000000Z"
            case .tenYears: "20360101000000Z"
            default: "20270301000000Z"
            }
            script += "openssl ca -batch -notext -config ca.cnf -extensions \(leaf) -in leaf.csr -out \(leaf).pem -startdate 20250101000000Z -enddate \(end)\n"
            script += "echo unique_subject=no > index.txt.attr; : > index.txt\n"
        }
        for name in Leaf.allCases.map(\.rawValue) + ["selfSigned", "selfSignedAddress"] {
            script += "openssl pkcs12 -export -inkey leaf.key -in \(name).pem -out \(name).p12 -passout pass:test\n"
        }
        script += Self.clientScript + Self.signatureScript
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "OPENSSL_CONF": "/private/etc/ssl/openssl.cnf"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestFailure("openssl failed") }
    }

    /// `client.pem` is signed by `middle.pem`, and that one by the authority. Its RSA key is in every format, and the ones of elliptic curves
    /// are in the two that exist.
    private static let clientScript = """
    openssl req -newkey rsa:2048 -nodes -keyout middle.key -out middle.csr -subj '/CN=Middle authority'
    openssl x509 -req -in middle.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 3650 -extfile ca.cnf -extensions authority -out middle.pem
    openssl req -newkey rsa:2048 -nodes -keyout client.key -out client.csr -subj '/CN=Client'
    openssl x509 -req -in client.csr -CA middle.pem -CAkey middle.key -CAcreateserial -days 3650 -extfile ca.cnf -extensions clientOnly -out client.pem
    cat client.pem middle.pem > clientChain.pem
    cat client.key middle.pem client.pem > clientAll.pem
    openssl rsa -in client.key -out client-pkcs1.key
    openssl rsa -in client.key -outform DER -out client-pkcs1.der
    openssl pkcs8 -topk8 -nocrypt -in client.key -outform DER -out client-pkcs8.der
    openssl pkcs8 -topk8 -v2 aes-256-cbc -in client.key -out client-aes256.key -passout file:pass.txt
    openssl pkcs8 -topk8 -v2 aes-128-cbc -in client.key -outform DER -out client-aes128.der -passout file:pass.txt
    openssl pkcs8 -topk8 -v2 des3 -in client.key -out client-des3.key -passout file:pass.txt
    openssl pkcs8 -topk8 -v1 PBE-MD5-DES -in client.key -out client-md5.key -passout file:pass.txt
    openssl rsa -aes256 -in client.key -out client-old-aes256.key -passout file:pass.txt
    openssl rsa -des3 -in client.key -out client-old-des3.key -passout file:pass.txt
    openssl pkcs12 -export -inkey client.key -in clientChain.pem -out client.p12 -passout file:pass.txt
    for curve in prime256v1 secp384r1 secp521r1 secp256k1; do
      openssl ecparam -name $curve -genkey -out $curve.key
      openssl pkcs8 -topk8 -nocrypt -in $curve.key -out $curve-pkcs8.key
      openssl req -new -x509 -key $curve.key -out $curve.pem -days 3650 -subj '/CN=Client'
    done

    """

    /// The certificate of a server for each kind of signature.
    private static let signatureScript = """
    for hash in sha1 sha224 sha256 sha384 sha512; do
      openssl req -new -x509 -$hash -key leaf.key -out rsa-$hash.pem -days 3650 -subj '/CN=\(host)'
      openssl req -new -x509 -$hash -key secp384r1.key -out ecdsa-$hash.pem -days 3650 -subj '/CN=\(host)'
    done
    for hash in sha256 sha384 sha512; do
      openssl req -new -x509 -$hash -sigopt rsa_padding_mode:pss -key leaf.key -out pss-$hash.pem -days 3650 -subj '/CN=\(host)'
    done
    openssl x509 -in rsa-sha224.pem -outform DER | openssl dgst -sha224 -r | cut -d' ' -f1 > rsa-sha224.hash
    for name in rsa-sha384 rsa-sha512; do openssl pkcs12 -export -inkey leaf.key -in $name.pem -out $name.p12 -passout pass:test; done

    """

    func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appending(path: name)) }

    /// As TLS gives it, with only the certificate of the server.
    func trust(_ leaf: Leaf) throws -> SecTrust {
        var certificate: SecCertificate?, trust: SecTrust?
        SecIdentityCopyCertificate(try identity(leaf), &certificate)
        guard SecTrustCreateWithCertificates(certificate as CFTypeRef, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { throw TestFailure("no trust") }
        return trust
    }

    func identity(_ leaf: Leaf) throws -> SecIdentity { try identity(named: leaf.rawValue) }

    func identity(named name: String) throws -> SecIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        let status = SecPKCS12Import(try Data(contentsOf: directory.appending(path: "\(name).p12")) as CFData, options, &items)
        guard status == errSecSuccess, let item = (items as? [[String: Any]])?.first, let identity = item[kSecImportItemIdentity as String]
        else { throw TestFailure("PKCS12 import failed: \(status)") }
        return identity as! SecIdentity
    }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
