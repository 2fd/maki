import DBCore
import Foundation
import Testing
@testable import DBMySQL

@Suite(.timeLimit(.minutes(1))) struct LoginTests {
    private func keys() throws -> TestKeys { try TestKeys.shared.get() }

    @Test func fastAuthentication() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        let login = try #require(server.connections[0].login.withLock { $0 })
        #expect(login.username == "root")
        #expect(login.database == "shop")
        #expect(login.plugin == "caching_sha2_password")
        #expect(login.attributes == ["program_name": AppIdentity.appName])
        #expect(await session.serverInfo == ServerInfo(product: "MySQL", version: "8.4.5"))
        #expect(await session.isAlive)
    }

    @Test func nativePassword() async throws {
        let server = try await FakeServer(.init(plugin: "mysql_native_password", login: .nativePassword))
        #expect(try await connect(server).execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }

    /// Without TLS the password travels encrypted with the RSA key of the server.
    @Test(arguments: ["secret", "contraseña larga con espacios", ""]) func fullAuthenticationWithPublicKey(password: String) async throws {
        let server = try await FakeServer(.init(login: .cachingSHA2(isCached: false), password: password, privateKey: keys().privateKey, publicKeyPEM: keys().publicKeyPEM))
        _ = try await connect(server, .interactive(readOnly: false), config(server, password: password))
    }

    @Test func fullAuthenticationWithTLS() async throws {
        let server = try await FakeServer(.init(login: .cachingSHA2(isCached: false), identity: keys().identity))
        let tls = TLSConfig(mode: .verifyFull, caCertificatePath: try keys().authority)
        let session = try await connect(server, .interactive(readOnly: false), config(server, tls: tls), serverName: TestKeys.host)
        #expect(await session.serverInfo.version == "8.4.5")
        #expect(try #require(server.connections[0].login.withLock { $0 }).capabilities & 1 << 11 != 0)
        try await session.ping()
    }

    @Test func certificateOfAnotherHostIsRefused() async throws {
        let server = try await FakeServer(.init(identity: keys().identity))
        let tls = TLSConfig(mode: .verifyFull, caCertificatePath: try keys().authority)
        let error = await failure { try await connect(server, .interactive(readOnly: false), config(server, tls: tls), serverName: "other.example.com") }
        guard case .tls = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test func preferFallsBackAndRequireDoesNot() async throws {
        let server = try await FakeServer()
        _ = try await connect(server, .interactive(readOnly: false), config(server, tls: TLSConfig(mode: .prefer)))
        let error = await failure { try await connect(server, .interactive(readOnly: false), config(server, tls: TLSConfig(mode: .require))) }
        guard case .tls = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test(arguments: ["mysql_native_password", "caching_sha2_password"]) func switchesPlugin(plugin: String) async throws {
        let server = try await FakeServer(.init(plugin: plugin == "caching_sha2_password" ? "mysql_native_password" : "caching_sha2_password", login: .switching(to: plugin)))
        _ = try await connect(server)
    }

    /// MariaDB may greet with a plugin that this client does not know, and then name the one of the account.
    @Test func unknownDefaultPlugin() async throws {
        let server = try await FakeServer(.init(plugin: "parsec", login: .switching(to: "mysql_native_password")))
        _ = try await connect(server)
    }

    @Test func clearPasswordNeedsTLS() async throws {
        let plain = try await FakeServer(.init(login: .switching(to: "mysql_clear_password")))
        let error = await failure { try await connect(plain) }
        #expect(error == .authentication("The server asks for the password without encryption. Turn on TLS for this connection to allow it."))

        let encrypted = try await FakeServer(.init(login: .switching(to: "mysql_clear_password"), identity: keys().identity))
        _ = try await connect(encrypted, .interactive(readOnly: false), config(encrypted, tls: TLSConfig(mode: .require)))
    }

    @Test func unsupportedPlugins() async throws {
        let server = try await FakeServer(.init(login: .switching(to: "authentication_ldap_sasl_client")))
        #expect(await failure { try await connect(server) } == .unsupported("The account uses the authentication plugin “authentication_ldap_sasl_client”, which is not supported."))
        // `Protocol::OldAuthSwitchRequest` is a lone 0xFE.
        let old = try await FakeServer(.init(login: .custom { peer, _ in try await peer.send([0xFE]) }))
        guard case .unsupported = await failure({ try await connect(old) }) else { Issue.record("accepted the old format"); return }
    }

    @Test func wrongPassword() async throws {
        let server = try await FakeServer()
        let error = await failure { try await connect(server, .interactive(readOnly: false), config(server, password: "hunter2")) }
        #expect(error == .authentication("Access denied for user 'root'@'localhost' (using password: YES)"))
    }

    @Test func otherErrorsKeepTheirNumber() async throws {
        let server = try await FakeServer(.init(login: .refused(1049, "Unknown database 'shop'")))
        #expect(await failure { try await connect(server) } == .server(ServerError(message: "Unknown database 'shop'", code: "1049")))
    }

    @Test(arguments: [TLSMode.disable, .require]) func fullServer(mode: TLSMode) async throws {
        let server = try await FakeServer(.init(greetingError: [0xFF, 0x10, 0x04] + Array("Too many connections".utf8)))
        #expect(await failure { try await connect(server, .interactive(readOnly: false), config(server, tls: TLSConfig(mode: mode))) } == .connection("Too many connections"))
    }

    @Test func endlessLoginStops() async throws {
        let server = try await FakeServer(.init(login: .custom { peer, _ in
            while true { try await peer.send([0x01, 0x03]) }
        }))
        #expect(await failure { try await connect(server) } == .protocolViolation("The server did not finish the login."))
    }

    @Test func silentServerTimesOut() async throws {
        let server = try await FakeServer(.init(login: .custom { _, _ in try await Task.sleep(for: .seconds(60)) }))
        let error = await failure {
            try await MySQLSession.connect(config: config(server), purpose: .interactive(readOnly: false), endpoint: server.endpoint, tlsServerName: "127.0.0.1",
                                           connectTimeout: .milliseconds(300))
        }
        guard case .timeout = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test func preparationTimesOut() async throws {
        let server = try await FakeServer { sql, _ in
            if sql.hasPrefix("SET NAMES") { try await Task.sleep(for: .seconds(60)) }
            return nil
        }
        let error = await failure {
            try await MySQLSession.connect(config: config(server), purpose: .interactive(readOnly: false), endpoint: server.endpoint, tlsServerName: "127.0.0.1",
                                           connectTimeout: .milliseconds(300))
        }
        guard case .timeout = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test(arguments: [
        ("8.0.36-0ubuntu0.22.04.1", "(Ubuntu)", "MySQL", "8.0.36"),
        ("5.5.5-10.11.6-MariaDB-1:10.11.6+maria~ubu2204", "mariadb.org binary distribution", "MariaDB", "10.11.6"),
        ("11.4.2-MariaDB-ubu2404", "", "MariaDB", "11.4.2"),
        ("8.0.11-TiDB-v7.5.0", "TiDB Server (Apache License 2.0)", "TiDB", "7.5.0"),
        ("8.0.30-Vitess", "Vitess", "Vitess", "8.0.30"),
        ("5.7.mysql_aurora.2.11.2", "MySQL Community Server (GPL)", "Aurora MySQL", "2.11.2"),
        ("8.0.35-27", "Percona Server (GPL), Release 27", "Percona Server", "8.0.35"),
    ])
    func detectsTheProduct(version: String, comment: String, product: String, number: String) async throws {
        let server = try await FakeServer(.init(version: version, comment: comment))
        #expect(await (try connect(server)).serverInfo == ServerInfo(product: product, version: number))
    }

    /// The driver splits and quotes text for a server without these modes (RO-4).
    @Test func normalisesTheMode() async throws {
        let server = try await FakeServer(.init(sqlMode: "REAL_AS_FLOAT,PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ANSI,NO_BACKSLASH_ESCAPES"))
        let session = try await connect(server)
        #expect(server.statements.contains("SET SESSION sql_mode = 'REAL_AS_FLOAT,PIPES_AS_CONCAT,IGNORE_SPACE'"))
        let result = try #require(try await session.execute("SELECT 1", options: ExecuteOptions()).first)
        #expect(result.notices.contains { $0.contains("ANSI_QUOTES") })
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).first?.notices == [], "said once")
    }

    @Test func passwordNeverReachesErrors() async throws {
        let server = try await FakeServer(.init(password: "other"))
        let configuration = config(server, password: "hunter2")
        for tls in [TLSMode.disable, .prefer, .require] {
            var configuration = configuration
            configuration.tls.mode = tls
            let error = await failure { try await connect(server, .interactive(readOnly: false), configuration) }
            let shown = String(describing: error) + (error?.localizedDescription ?? "")
            #expect(error != nil)
            #expect(!shown.contains("hunter2"))
        }
    }
}
