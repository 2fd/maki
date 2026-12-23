import DBCore
import DBNet
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

/// The CLI of a cloud. Nothing runs: the test says what each call answers.
private final class FakeCloud: CommandRunning {
    private let home: URL
    private let made = Mutex<[[String]]>([])
    private let answer: @Sendable (Int) async throws -> String
    var calls: [[String]] { made.withLock { $0 } }

    init(_ answer: @escaping @Sendable (Int) async throws -> String) throws {
        self.answer = answer
        home = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appending(path: "dbmysql-home-\(UUID().uuidString)")
        // `CloudLogins` looks for the programs before it runs them.
        for tool in ["google-cloud-sdk/bin/gcloud", "aws-cli/aws"].map({ home.appending(path: $0) }) {
            try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/usr/bin/false\n".utf8).write(to: tool)
            guard chmod(tool.path(percentEncoded: false), 0o755) == 0 else { throw TestFailure("chmod: \(errno)") }
        }
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    var logins: CloudLogins { CloudLogins(runner: self, home: home) }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: Duration) async throws -> CommandOutput {
        let text = try await answer(made.withLock { $0.append(arguments); return $0.count })
        return CommandOutput(status: 0, output: Data((text + "\n").utf8))
    }
}

/// Aurora, RDS, Cloud SQL and PlanetScale: PG-1, PG-2 and PG-4.
@Suite(.timeLimit(.minutes(1))) struct ManagedServiceTests {
    private static let amazon = HostPort(host: TestKeys.amazonHost, port: 3306)

    private static func token(_ number: Int = 1) -> String {
        "\(amazon)/?Action=connect&DBUser=ana&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=20990115T080000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host"
            + "&X-Amz-Security-Token=\(String(repeating: "FwoGZXIvYXdzE%2F", count: 80))&X-Amz-Signature=0123abcd\(number)"
    }

    /// A server that asks for the password as it is, as the plugins of IAM do.
    private static func server(_ password: String, respond: @escaping FakeServer.Respond = { _, _ in nil }) async throws -> FakeServer {
        try await FakeServer(.init(login: .switching(to: "mysql_clear_password"), password: password, identity: TestKeys.shared.get().identity), respond: respond)
    }

    private static func configuration(_ server: HostPort, _ authentication: Authentication?, mode: TLSMode = .verifyFull) throws -> ConnectionConfig {
        ConnectionConfig(name: "Test", engine: .mysql, hosts: [server], username: "ana", password: "never used", database: "shop",
                         tls: TLSConfig(mode: mode, caCertificatePath: try TestKeys.shared.get().authority), authentication: authentication)
    }

    // MARK: IAM

    /// AWS signs the name and the port of the database, and not the ones of the tunnel.
    @Test func logsInWithTheTokenOfAmazon() async throws {
        let cloud = try FakeCloud { Self.token($0) }, server = try await Self.server(Self.token())
        let config = try Self.configuration(Self.amazon, .awsIAM(AWSIdentity()))
        let session = try await connect(server, .agent(readOnly: true), config, serverName: Self.amazon.host, logins: cloud.logins)
        #expect(await session.isAlive)
        #expect(cloud.calls == [["rds", "generate-db-auth-token", "--hostname=\(Self.amazon.host)", "--port=3306", "--username=ana", "--region=us-east-1"]])
    }

    /// `KILL QUERY` and reconnecting need a login too.
    @Test func everyConnectionLogsInWithAToken() async throws {
        let cloud = try FakeCloud { Self.token($0) }
        let server = try await Self.server(Self.token()) { sql, peer in
            guard sql == "SELECT SLEEP(60)" else { return nil }
            try await peer.waitForKill()
            return .error(1317, "Query execution was interrupted")
        }
        let config = try Self.configuration(Self.amazon, .awsIAM(AWSIdentity()))
        let session = try await connect(server, .interactive(readOnly: false), config, serverName: Self.amazon.host, logins: cloud.logins)
        let running = Task { try await session.execute("SELECT SLEEP(60)", options: ExecuteOptions()) }
        while !server.statements.contains("SELECT SLEEP(60)") { try await Task.sleep(for: .milliseconds(5)) }
        // Every connection of this server has the same number while it greets: only the login matters here.
        await session.cancel()
        while server.connections.count < 2 || server.connections[1].login.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.connections[1].login.withLock { $0?.username } == "ana")
        server.connections[0].kill()
        #expect(await failure { try await running.value } == .cancelled)

        server.connections[0].reset()
        while await session.isAlive { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
        #expect(cloud.calls.count == 1, "the token still works")
    }

    @Test func explainsARefusedTokenAndForgetsIt() async throws {
        let cloud = try FakeCloud { "ya29.token-number-\($0)-0123456789" }, server = try await Self.server("ya29.token-number-2-0123456789"), logins = cloud.logins
        let config = try Self.configuration(HostPort(host: TestKeys.host, port: 3306), .googleIAM(GoogleIdentity()))
        let error = await failure { try await connect(server, .interactive(readOnly: false), config, serverName: TestKeys.host, logins: logins) }
        guard case .authentication(let message) = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(message.contains("Access denied") && message.contains("cloudsql.instances.login") && !message.contains("ya29"))
        #expect(await (try connect(server, .interactive(readOnly: false), config, serverName: TestKeys.host, logins: logins)).isAlive)
        #expect(cloud.calls.count == 2)
    }

    /// `mysql_clear_password` gives the token to whoever is at the other end.
    @Test(arguments: [TLSMode.disable, .prefer, .require]) func aTokenNeedsAServerThatIsKnown(mode: TLSMode) async throws {
        let cloud = try FakeCloud { Self.token($0) }, server = try await Self.server(Self.token())
        let config = try Self.configuration(Self.amazon, .awsIAM(AWSIdentity()), mode: mode)
        guard case .tls = await failure({ try await connect(server, .agent(readOnly: true), config, serverName: Self.amazon.host, logins: cloud.logins) }) else {
            Issue.record("it went on"); return
        }
        #expect(cloud.calls.isEmpty && server.connections.isEmpty)
    }

    @Test func theToolDoesNotUseTheTimeOfTheServer() async throws {
        let cloud = try FakeCloud { try await Task.sleep(for: .seconds(4)); return Self.token($0) }, server = try await Self.server(Self.token())
        let config = try Self.configuration(Self.amazon, .awsIAM(AWSIdentity()))
        #expect(await (try connect(server, .agent(readOnly: true), config, serverName: Self.amazon.host, timeout: .seconds(3), logins: cloud.logins)).isAlive)
    }

    // MARK: Certificates

    @Test func everyConnectionShowsTheCertificate() async throws {
        let keys = try TestKeys.shared.get()
        let server = try await FakeServer(.init(identity: keys.identity, asksForCertificate: true)) { sql, peer in
            guard sql == "SELECT SLEEP(60)" else { return nil }
            try await peer.waitForKill()
            return .error(1317, "Query execution was interrupted")
        }
        let session = try await connect(server, .interactive(readOnly: false), config(server, tls: TLSConfig(mode: .require, clientIdentity: keys.clientIdentity)))
        let running = Task { try await session.execute("SELECT SLEEP(60)", options: ExecuteOptions()) }
        while !server.statements.contains("SELECT SLEEP(60)") { try await Task.sleep(for: .milliseconds(5)) }
        await session.cancel()
        while server.clientCertificates.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        server.connections[0].kill()
        #expect(await failure { try await running.value } == .cancelled)
        #expect(Set(server.clientCertificates) == [keys.certificate])
        #expect(await failure { try await connect(server, .interactive(readOnly: false), config(server, tls: TLSConfig(mode: .require))) } != nil)
    }

    // MARK: Agents

    /// What `SessionFactory` gives to a driver for an agent (D13): nothing of the login of the user is left.
    @Test func anAgentOnlyUsesItsOwnLogin() async throws {
        let server = try await FakeServer(.init(password: "agent-Pass"))
        var configuration = config(server, password: "user-Pass")
        configuration.agentCredentials = AgentCredentials(username: "reader", password: "agent-Pass")
        let purpose = SessionPurpose.agent(readOnly: true)
        _ = try await connect(server, purpose, configuration.forSession(purpose))
        #expect(server.connections.map { $0.login.withLock { $0?.username } } == ["reader"])
    }

    // MARK: Address and time

    private static func settings(_ host: HostPort, _ options: [String: String] = [:], tls: TLSMode = .disable, ssh: SSHConfig? = nil, authentication: Authentication? = nil) throws -> LinkSettings {
        let config = ConnectionConfig(name: "", engine: .mysql, hosts: [host], tls: TLSConfig(mode: tls), ssh: ssh, options: options, authentication: authentication)
        return try LinkSettings(config: config, endpoint: host, tlsServerName: host.host, isInteractive: true, connectTimeout: .seconds(15), logins: .shared)
    }

    @Test(arguments: [(["connect_timeout": "30"], 30), (["connect-timeout": "1"], 2), (["connectTimeout": "45000"], 45), (["connectTimeout": "30"], 2), (["connect_timeout": "soon"], 15),
                      (["connect_timeout": "0"], 600), ([:], 15)] as [([String: String], Int)])
    func waitsAsLongAsTheConnectionSays(options: [String: String], seconds: Int) throws {
        #expect(try Self.settings(HostPort(host: "a", port: 1), options).connectTimeout == .seconds(seconds))
    }

    @Test func connectsToASocket() async throws {
        let socket = HostPort(host: "/tmp/maki-nothing/acme:us-east1:main", port: 3306)
        let config = ConnectionConfig(name: "", engine: .mysql, hosts: [socket], tls: TLSConfig(mode: .disable))
        let error = await failure {
            try await MySQLSession.connect(config: config, purpose: .interactive(readOnly: false), endpoint: socket, tlsServerName: "", connectTimeout: .seconds(5))
        }
        guard case .connection(let message) = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(message.contains(socket.host))
        // Going on without what the connection asks for would be a promise that nobody keeps.
        #expect(throws: DBError.self) { try Self.settings(socket, tls: .require) }
        #expect(throws: DBError.self) { try Self.settings(socket, ssh: SSHConfig(host: "bastion")) }
        #expect(throws: DBError.self) { try Self.settings(socket, authentication: .googleIAM(GoogleIdentity())) }
    }

    @Test(arguments: [(TestKeys.amazonHost, true), ("db1.c7tj4example.us-east-1.rds.amazonaws.com", false), ("the-proxy.proxy-demo.us-east-1.rds.amazonaws.com", false)])
    func explainsThatAuroraMayBeWakingUp(host: String, isExplained: Bool) async throws {
        let server = try await FakeServer(.init(login: .custom { _, _ in try await Task.sleep(for: .seconds(60)) }))
        var configuration = config(server)
        configuration.hosts = [HostPort(host: host, port: 3306)]
        guard case .timeout(let message) = await failure({ try await connect(server, .interactive(readOnly: false), configuration, timeout: .milliseconds(300)) }) else {
            Issue.record("it did not time out"); return
        }
        #expect(message.contains("wake up") == isExplained)
    }
}
