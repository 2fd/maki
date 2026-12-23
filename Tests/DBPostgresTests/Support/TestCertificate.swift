import CryptoKit
import DBCore
import Foundation
import Security

/// A certificate for `db.example.com` and a database of Amazon, with its authority, made with the system `openssl` once per test run.
struct TestCertificate: Sendable {
    static let shared: Result<TestCertificate, any Error> = Result { try TestCertificate() }
    static let host = "db.example.com", amazonHost = "shop.cluster-c7tj4example.us-east-1.rds.amazonaws.com"

    private static let passphrase = "test"
    private let pkcs12: Data
    private let folder: TemporaryFolder
    /// File with the authority.
    let authority: String
    /// PEM files with the certificate and its key, for programs.
    let files: (certificate: String, key: String)
    /// DER
    let certificate: Data

    private init() throws {
        let folder = try TemporaryFolder()
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.currentDirectoryURL = URL(filePath: folder.path)
        process.arguments = ["-c", """
            set -e
            openssl() { /usr/bin/openssl "$@"; }
            openssl req -newkey rsa:2048 -nodes -x509 -keyout ca.key -out ca.pem -days 30 -subj '/CN=Test authority'
            openssl req -newkey rsa:2048 -nodes -keyout key.pem -out leaf.csr -subj /CN=\(Self.host)
            printf 'subjectAltName=DNS:\(Self.host),DNS:\(Self.amazonHost)\\n' > leaf.ext
            openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 30 -sha256 -extfile leaf.ext -out cert.pem
            openssl x509 -in cert.pem -outform DER -out cert.der
            openssl pkcs12 -export -inkey key.pem -in cert.pem -out identity.p12 -passout pass:\(Self.passphrase)
            chmod 600 key.pem
            """]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestFailure("openssl failed") }
        self.folder = folder
        func path(_ name: String) -> String { "\(folder.path)/\(name)" }
        func read(_ name: String) throws -> Data { try Data(contentsOf: URL(filePath: path(name))) }
        pkcs12 = try read("identity.p12")
        certificate = try read("cert.der")
        authority = path("ca.pem")
        files = (path("cert.pem"), path("key.pem"))
        // The files are read while the tests run.
        atexit { if case .success(let made) = TestCertificate.shared { try? FileManager.default.removeItem(atPath: made.folder.path) } }
    }

    /// `tls-server-end-point` of RFC 5929: the certificate is signed with SHA-256.
    var endPoint: Data { Data(SHA256.hash(data: certificate)) }

    /// The same one, for clients.
    var clientIdentity: ClientIdentity { ClientIdentity(format: .pkcs12, certificate: pkcs12, passphrase: Self.passphrase) }

    func identity() throws -> SecIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase: Self.passphrase, kSecImportToMemoryOnly: true] as CFDictionary
        let status = SecPKCS12Import(pkcs12 as CFData, options, &items)
        guard status == errSecSuccess, let item = (items as? [[String: Any]])?.first, let identity = item[kSecImportItemIdentity as String] else {
            throw TestFailure("PKCS12 import failed: \(status)")
        }
        return identity as! SecIdentity
    }
}
