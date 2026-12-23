import Foundation
import Security

/// A self-signed certificate for `db.example.com`, made with the system `openssl` once per test run.
struct TestCertificate: Sendable {
    static let shared: Result<TestCertificate, any Error> = Result { try TestCertificate() }

    private let pkcs12: Data

    private init() throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        let directory = (base ?? FileManager.default.temporaryDirectory).appending(path: "dbpostgres-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.currentDirectoryURL = directory
        process.arguments = ["-c", """
            set -e
            /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 30 -subj /CN=db.example.com
            /usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -out identity.p12 -passout pass:test
            """]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestFailure("openssl failed") }
        pkcs12 = try Data(contentsOf: directory.appending(path: "identity.p12"))
    }

    func identity() throws -> SecIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        let status = SecPKCS12Import(pkcs12 as CFData, options, &items)
        guard status == errSecSuccess, let item = (items as? [[String: Any]])?.first, let identity = item[kSecImportItemIdentity as String] else {
            throw TestFailure("PKCS12 import failed: \(status)")
        }
        return identity as! SecIdentity
    }
}
