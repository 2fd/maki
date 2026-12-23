import DBCore
import DBLanguage
import DBNet
import Foundation
import Security
import Testing
@testable import DBMongo

/// Logins without the password of the connection: X.509 (ATL-2), the user of agents (D13), and the ones that are only explained (ATL-5).
@Suite(.timeLimit(.minutes(1)))
struct CertificateLoginTests {
    private static let certificates = Result { try Certificates() }
    private static let options = ["authMechanism": "MONGODB-X509", "authSource": "$external"]

    private func connect(_ server: FakeServer, purpose: SessionPurpose = .interactive(readOnly: false), username: String? = nil, password: String? = nil,
                         tls: TLSConfig? = nil) async throws -> MongoSession {
        var config = ConnectionConfig.mongo([server.endpoint], username: username, password: password, options: Self.options)
        // The one of the server is signed by itself.
        config.tls = try tls ?? TLSConfig(mode: .require, clientIdentity: Self.certificates.get().identity)
        return try await MongoSession.connect(config: config, purpose: purpose, endpoint: server.endpoint, tlsServerName: "db.example.com", connectTimeout: .seconds(10))
    }

    private func database(_ user: FakeDatabase.User? = nil) async -> FakeDatabase {
        let database = FakeDatabase(user: user ?? .init(name: "nobody"))
        await database.configure { $0.certificateSubject = "CN=ana,O=Shop" }
        return database
    }

    /// One command, on `$external`: https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#mongodb-x509
    @Test(arguments: [nil, "CN=ana,O=Shop"]) func theCertificateIsTheLogin(username: String?) async throws {
        let certificates = try Self.certificates.get()
        let server = try await database().start(identity: certificates.server)
        let session = try await connect(server, username: username)
        try await session.ping()
        #expect(server.clientCertificates.first == certificates.clientCertificate)
        #expect(server.requests.map(\.name) == ["isMaster", "authenticate", "buildInfo", "ping"])
        var expected: MongoDocument = ["authenticate": 1, "mechanism": "MONGODB-X509"]
        expected["user"] = username.map(MongoValue.string)
        #expect(server.requests[1].command.body == expected && server.requests[1].database == "$external")
        #expect(server.requests[0].command["saslSupportedMechs"] == nil)
    }

    @Test func aRejectedCertificateSaysNothingOfTheUser() async throws {
        let server = try await database().start(identity: Self.certificates.get().server)
        let error = await failure { try await connect(server, username: "CN=another") }
        #expect(error?.kind == .authentication && error?.message.contains("certificate") == true && error?.message.contains("CN=") == false)
        for (code, text) in [(8000, "needs a user"), (334, "does not accept"), (5, "failed (Odd)")] as [(Int32, String)] {
            let database = await database()
            await database.override("authenticate", .reply(["ok": 0, "code": .int32(code), "codeName": "Odd", "errmsg": "CN=ana"]))
            let error = await failure { try await connect(try await database.start(identity: Self.certificates.get().server)) }
            #expect(error?.kind == .authentication && error?.message.contains(text) == true && error?.message.contains("CN=") == false)
        }
    }

    /// Before connecting to anybody.
    @Test func whatACertificateLoginNeeds() async throws {
        let server = try await database().start(), identity = try Self.certificates.get().identity
        #expect(await failure { try await connect(server, tls: TLSConfig(mode: .verifyFull)) }?.kind == .authentication)
        #expect(await failure { try await connect(server, password: "x") }?.kind == .authentication)
        // These can end in a connection without TLS, which has no certificates.
        for mode in [TLSMode.disable, .prefer] { #expect(await failure { try await connect(server, tls: TLSConfig(mode: mode, clientIdentity: identity)) }?.kind == .tls) }
        #expect(server.connectionCount == 0)
    }

    /// The certificate opens the TLS connection, and it never is the user of an agent that has its own.
    @Test func agentsDoNotUseTheCertificateOfTheUser() async throws {
        let user = FakeDatabase.User(name: "agent", password: "of the agent"), server = try await database(user).start(identity: Self.certificates.get().server)
        let session = try await connect(server, purpose: .agent(readOnly: true), username: user.name, password: user.password)
        try await session.ping()
        #expect(server.requests.first?.command["saslSupportedMechs"] == "admin.agent")
        #expect(!server.requests.contains { $0.name == "authenticate" } && server.requests.contains { $0.name == "saslStart" && $0.database == "admin" })
    }

    @Test func agentsWithAUserOfTheirOwn() async throws {
        let agent = FakeDatabase.User(name: "agent", password: "of the agent"), server = try await FakeDatabase(user: agent).start()
        var config = ConnectionConfig.mongo([server.endpoint], username: "ana", password: "of ana", options: ["authSource": "admin"])
        config.agentCredentials = AgentCredentials(username: agent.name, password: agent.password)
        for purpose in [SessionPurpose.agent(readOnly: true), .agent(readOnly: false)] {
            let session = try await MongoSession.connect(config: config.forSession(purpose), purpose: purpose, endpoint: server.endpoint, tlsServerName: "", connectTimeout: .seconds(5))
            try await session.ping()
        }
        #expect(server.requests.filter { $0.name == "isMaster" }.allSatisfy { $0.command["saslSupportedMechs"] == "admin.agent" })
    }

    /// What stays of a login with a certificate when somebody changes it for a password.
    @Test func usersWithAPasswordAreNotExternal() async throws {
        let server = try await FakeDatabase(user: .init()).start()
        let session = try await DBMongoTests.connect(server, username: "ana", password: FakeDatabase.User().password, options: ["authSource": "$external"])
        try await session.ping()
    }

    @Test func secretsAreNotPrinted() throws {
        let config = ConnectionConfig.mongo(username: "ana", password: "hunter2")
        let dialer = try MongoDialer(config: config, purpose: .agent(readOnly: true), endpoint: HostPort(host: "a", port: 1), tlsServerName: "a", connectTimeout: .seconds(1))
        var text = "\(dialer)"
        dump(dialer, to: &text)
        #expect(!text.contains("hunter2"))
    }

    @Test(arguments: [("MONGODB-OIDC", "Single sign-on"), ("mongodb-aws", "AWS IAM"), ("GSSAPI", "Kerberos"), ("PLAIN", "SCRAM-SHA-256"), ("SCRAM-SHA-512", "SCRAM-SHA-512")])
    func theOthersAreExplained(mechanism: String, reason: String) {
        #expect { try MongoOptions(.mongo(options: ["authMechanism": mechanism])) } throws: { error in
            guard case .unsupported(let message)? = error as? DBError else { return false }
            return message.contains(reason)
        }
    }
}

/// Made with the `openssl` of the system for each test run. `SecIdentity` never changes, although macOS does not declare it.
private struct Certificates: @unchecked Sendable {
    let server: SecIdentity
    /// One file with both, as Atlas gives it.
    let identity: ClientIdentity
    let clientCertificate: Data

    init() throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let folder = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appending(path: "dbmongo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-c", """
            set -e
            for name in server client; do openssl req -x509 -newkey rsa:2048 -nodes -keyout $name.key -out $name.pem -days 30 -subj "/CN=$name"; done
            openssl pkcs12 -export -inkey server.key -in server.pem -out server.p12 -passout pass:test
            openssl x509 -in client.pem -outform DER -out client.der
            cat client.pem client.key > atlas.pem
            """]
        process.currentDirectoryURL = folder
        process.environment = ["PATH": "/usr/bin:/bin", "OPENSSL_CONF": "/private/etc/ssl/openssl.cnf"]
        (process.standardInput, process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
        try process.run()
        process.waitUntilExit()
        identity = ClientIdentity(format: .pem, certificate: try Data(contentsOf: folder.appending(path: "atlas.pem")))
        clientCertificate = try Data(contentsOf: folder.appending(path: "client.der"))
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        SecPKCS12Import(try Data(contentsOf: folder.appending(path: "server.p12")) as CFData, options, &items)
        guard let item = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else { throw DBError.file("There is no certificate for the server.") }
        server = item as! SecIdentity
    }
}
