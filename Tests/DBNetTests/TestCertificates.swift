import Foundation
import Security

/// Certificates made with the system `openssl` for each test run.
struct TestCertificates: Sendable {
    enum Leaf: String, CaseIterable { case valid, wrongHost, tenYears, commonNameOnly, clientOnly, expired }

    static let shared: Result<TestCertificates, any Error> = Result {
        let certificates = try TestCertificates()
        atexit { if case .success(let made) = TestCertificates.shared { try? FileManager.default.removeItem(at: made.directory) } }
        return certificates
    }
    static let host = "db.example.com"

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
        """
        try Data(configuration.utf8).write(to: directory.appending(path: "ca.cnf"))
        try Data().write(to: directory.appending(path: "index.txt"))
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
