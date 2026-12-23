import DBCore
import DBNet
import Foundation
// Keys and identities never change once made.
@preconcurrency import Security
@testable import DBMySQL

/// Bytes of a hex dump; anything after two spaces or `|` marks in the documentation must be left out by the caller.
func hex(_ text: String) -> Data {
    let digits = text.filter { !$0.isWhitespace }
    var bytes = Data()
    var index = digits.startIndex
    while index < digits.endIndex {
        let end = digits.index(index, offsetBy: 2)
        bytes.append(UInt8(digits[index..<end], radix: 16)!)
        index = end
    }
    return bytes
}

/// The `DBError` that an operation throws, or `nil`.
func failure(_ operation: () async throws -> some Any) async -> DBError? {
    do { _ = try await operation() } catch { return error as? DBError }
    return nil
}

func config(_ server: FakeServer, password: String? = "secret", database: String? = "shop", tls: TLSConfig = TLSConfig(mode: .disable)) -> ConnectionConfig {
    ConnectionConfig(name: "Test", engine: .mysql, hosts: [server.endpoint], username: "root", password: password, database: database, tls: tls)
}

extension MySQLSession.Tuning {
    /// Short waits, so that the tests of a server that does not answer end soon.
    static let fast = Self(pace: .init(patience: .milliseconds(300), undoPatience: .milliseconds(600), interval: .milliseconds(100), limitGrace: .zero))
}

func connect(_ server: FakeServer, _ purpose: SessionPurpose = .interactive(readOnly: false), _ configuration: ConnectionConfig? = nil,
             serverName: String = "127.0.0.1", tuning: MySQLSession.Tuning = MySQLSession.Tuning(), timeout: Duration = .seconds(10),
             logins: CloudLogins = .shared) async throws -> MySQLSession {
    try await MySQLSession.connect(config: configuration ?? config(server), purpose: purpose, endpoint: server.endpoint, tlsServerName: serverName,
                                   connectTimeout: timeout, tuning: tuning, logins: logins)
}

/// Keys and a certificate made with the system `openssl` for each test run.
struct TestKeys: Sendable {
    static let shared = Result { try TestKeys() }
    static let host = "db.example.com", amazonHost = "shop.cluster-c7tj4example.us-east-1.rds.amazonaws.com"

    let authority: String
    let publicKeyPEM: String
    let privateKey: SecKey
    let identity: SecIdentity
    /// The same one, for clients, and its certificate in DER.
    let clientIdentity: ClientIdentity, certificate: Data

    private init() throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        let directory = (base ?? FileManager.default.temporaryDirectory).appending(path: "dbmysql-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The CA file is read while the tests run.
        atexit { if case .success(let keys) = TestKeys.shared { try? FileManager.default.removeItem(atPath: (keys.authority as NSString).deletingLastPathComponent) } }
        let script = """
        set -e
        openssl genrsa -out rsa.pem 2048
        openssl rsa -in rsa.pem -pubout -out rsa.pub
        openssl rsa -in rsa.pem -outform DER -out rsa.der
        openssl req -newkey rsa:2048 -nodes -x509 -keyout ca.key -out ca.pem -days 3650 -subj '/CN=Test authority'
        openssl req -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj '/CN=\(Self.host)'
        printf 'subjectAltName=DNS:\(Self.host),DNS:\(Self.amazonHost)\\n' > leaf.ext
        openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 90 -sha256 -extfile leaf.ext -out leaf.pem
        openssl x509 -in leaf.pem -outform DER -out leaf.der
        openssl pkcs12 -export -inkey leaf.key -in leaf.pem -out leaf.p12 -passout pass:test
        """
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "OPENSSL_CONF": "/private/etc/ssl/openssl.cnf"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestFailure("openssl failed") }

        func read(_ name: String) throws -> Data { try Data(contentsOf: directory.appending(path: name)) }
        authority = directory.appending(path: "ca.pem").path(percentEncoded: false)
        publicKeyPEM = String(decoding: try read("rsa.pub"), as: UTF8.self)
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let key = SecKeyCreateWithData(try read("rsa.der") as CFData, attributes, nil) else { throw TestFailure("the private key is not valid") }
        privateKey = key
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        guard SecPKCS12Import(try read("leaf.p12") as CFData, options, &items) == errSecSuccess, let item = (items as? [[String: Any]])?.first,
              let identity = item[kSecImportItemIdentity as String] else { throw TestFailure("PKCS12 import failed") }
        self.identity = identity as! SecIdentity
        clientIdentity = ClientIdentity(format: .pkcs12, certificate: try read("leaf.p12"), passphrase: "test")
        certificate = try read("leaf.der")
    }
}
