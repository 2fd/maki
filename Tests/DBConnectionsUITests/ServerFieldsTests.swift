import DBCore
import Foundation
import Testing
@testable import DBConnectionsUI

@Suite struct ServerFieldsTests {
    private static let configs: [ConnectionConfig] = [
        makeConnection("plain"),
        makeConnection("port", port: 6432),
        makeConnection("ipv6", host: "2001:db8::1", port: 5433),
        makeConnection("cache", engine: .redis, database: "3"),
        ConnectionConfig(name: "memcached", engine: .memcached, hosts: [HostPort(host: "cache", port: 11211)], tls: TLSConfig(mode: .disable)),
        ConnectionConfig(name: "replicas", engine: .mongodb, hosts: [HostPort(host: "a", port: 27017), HostPort(host: "::1", port: 27018)],
                         username: "ada", password: " p@ss ", database: "events", options: ["replicaSet": "rs0", "authSource": "admin"]),
        ConnectionConfig(name: "atlas", engine: .mongodb, hosts: [HostPort(host: "cluster0.abc.mongodb.net", port: 27017)], usesSRV: true,
                         tls: TLSConfig(mode: .verifyFull)),
        ConnectionConfig(name: "tunnel", engine: .mysql, hosts: [HostPort(host: "db.internal", port: 3306)],
                         tls: TLSConfig(mode: .verifyCA, caCertificatePath: "/etc/ca.pem"),
                         ssh: SSHConfig(host: "bastion", port: 2222, username: "deploy", identityFile: "~/.ssh/id_ed25519")),
        ConnectionConfig(name: "sockets", engine: .postgres, hosts: [HostPort(host: "localhost", port: 5432)], ssh: SSHConfig(host: "bastion")),
    ]

    @Test(arguments: configs)
    func aSavedConnectionSurvivesTheForm(_ config: ConnectionConfig) throws {
        let fields = ServerFields(config)
        #expect(fields.problems.isEmpty)
        #expect(try #require(fields.apply(to: config)) == config)
    }

    @Test(arguments: ["localhost", " db.example.com ", "10.0.0.1", "::1", "[::1]", "fe80::1%en0", "db_1.internal"])
    func validHosts(_ host: String) {
        var fields = ServerFields()
        fields.host = host
        #expect(fields.problems.isEmpty)
        #expect(fields.hosts?.count == 1)
        #expect(fields.hosts?.first?.port == 5432)
    }

    @Test(arguments: ["", "   ", "my host", "-oProxyCommand=touch", "a/b", "ada@host", "host:5433", "a,,b", "a;b", "host)", "\"host\"", "http://host", "[::1",
                      ":5432", "a%41b", "host?x=1", "host#1", String(repeating: "a", count: 300), "a\u{0}b", "a\nb"])
    func invalidHosts(_ host: String) {
        var fields = ServerFields()
        fields.host = host
        #expect(fields.problems[.host] != nil)
        #expect(fields.apply(to: makeConnection("x")) == nil)
    }

    @Test func severalServersAreOnlyForMongoDB() {
        var fields = ServerFields()
        fields.kind = .mongodb
        fields.host = "a, b:27018 ,[::1]:27019"
        #expect(fields.hosts == [HostPort(host: "a", port: 27017), HostPort(host: "b", port: 27018), HostPort(host: "::1", port: 27019)])
        for text in ["a,,b", "a,", "a:0", "a:99999", "a b"] {
            fields.host = text
            #expect(fields.problems[.host] != nil, "\(text)")
        }
        fields.host = "a,b"
        fields.usesSRV = true
        #expect(fields.problems[.host] != nil)
    }

    @Test(arguments: [("", 5432), (" 6432 ", 6432), ("1", 1), ("65535", 65535)])
    func validPorts(_ text: String, _ port: Int) {
        var fields = ServerFields()
        fields.host = "db"
        fields.port = text
        #expect(fields.hosts?.first?.port == port)
    }

    @Test(arguments: ["0", "65536", "-1", "+80", "80a", "5 432", "99999999999999999999", "٥٤٣٢"])
    func invalidPorts(_ text: String) {
        var fields = ServerFields()
        fields.host = "db"
        fields.port = text
        #expect(fields.problems == [.port: "The port must be a number from 1 to 65535."])
        fields.usesSSH = true
        fields.sshHost = "bastion"
        fields.sshPort = text
        #expect(fields.problems[.sshPort] != nil)
    }

    @Test func sshCannotGetOptionsOrCommands() {
        var fields = ServerFields()
        fields.host = "db"
        fields.usesSSH = true
        for text in ["", "-oProxyCommand=id", "a b", "$(id)", "a;id", "`id`", "a|b", "a\nb"] {
            fields.sshHost = text
            #expect(fields.problems[.sshHost] != nil, "\(text)")
        }
        fields.sshHost = "ada@bastion.example.com"
        #expect(fields.problems.isEmpty)
        fields.sshUsername = "-l"
        fields.sshIdentityFile = "-F/tmp/config"
        #expect(Set(fields.problems.keys) == [.sshUsername, .sshIdentityFile])
        // What is hidden cannot have problems.
        fields.usesSSH = false
        #expect(fields.problems.isEmpty)
        #expect(fields.apply(to: makeConnection("x"))?.ssh == nil)
    }

    @Test func redisDatabasesAreNumbers() {
        var fields = ServerFields()
        fields.kind = .redis
        fields.host = "cache"
        for (text, isValid) in [("", true), ("0", true), (" 15 ", true), ("-1", false), ("shop", false), ("1.5", false)] {
            fields.database = text
            #expect(fields.problems.isEmpty == isValid, "\(text)")
        }
    }

    @Test func parametersNeedDifferentNames() {
        var fields = ServerFields()
        fields.host = "db"
        fields.parameters = [.init(), .init()]
        #expect(fields.problems.isEmpty)
        #expect(fields.apply(to: makeConnection("x"))?.options == [:])
        fields.parameters = [.init(key: "", value: "5")]
        #expect(fields.problems[.parameters] != nil)
        fields.parameters = [.init(key: "a", value: "1"), .init(key: " a ", value: "2")]
        #expect(fields.problems[.parameters] != nil)
    }

    @Test func parametersWithSecretsAreRecognised() {
        #expect(ServerFields.Parameter(key: "sslpassword", value: "").isSecret)
        #expect(ServerFields.Parameter(key: "authMechanismProperties", value: "AWS_SESSION_TOKEN:abc").isSecret)
        #expect(!ServerFields.Parameter(key: "application_name", value: "web").isSecret)
    }

    @Test func changingTheEngineMovesTheDefaults() {
        var fields = ServerFields()
        fields.host = "db"
        fields.port = "5433"
        fields.database = "shop"
        fields.parameters = [.init(key: "application_name", value: "web")]
        fields.change(to: .mongodb)
        #expect(fields.host == "db:5433" && fields.port.isEmpty)
        #expect(fields.tlsMode == .disable)
        #expect(fields.parameters.isEmpty)
        #expect(fields.database == "shop")
        fields.host = "one:27017, two"
        fields.usesSRV = true
        fields.change(to: .mysql)
        // With SRV the text is one name, so this one was not valid and stays for the user to fix.
        #expect(!fields.usesSRV)
        #expect(fields.tlsMode == .prefer)
        #expect(fields.host == "one" && fields.port.isEmpty)
        fields.port = "3306"
        fields.tlsMode = .verifyFull
        fields.change(to: .redis)
        #expect(fields.tlsMode == .verifyFull)
        #expect(fields.port == "3306")
    }

    @Test func aCertificateIsOnlyKeptWhereItIsShown() {
        var fields = ServerFields()
        fields.host = "db"
        fields.caCertificatePath = "/ca.pem"
        fields.tlsMode = .require
        #expect(fields.hasCACertificate)
        #expect(fields.apply(to: makeConnection("x"))?.tls.caCertificatePath == "/ca.pem")
        fields.tlsMode = .disable
        #expect(!fields.hasCACertificate)
        #expect(fields.apply(to: makeConnection("x"))?.tls == TLSConfig(mode: .disable))
    }

    @Test func zeroBytesAreRefused() {
        var fields = ServerFields()
        fields.host = "db"
        fields.login.username = "a\0"
        fields.login.password = "b\0"
        fields.database = "c\0"
        #expect(Set(fields.problems.keys) == [.username, .password, .database])
    }

    @Test func descriptionsHaveNoSecrets() {
        var fields = ConnectionFields(makeConnection("Shop", password: "hunter2"))
        fields.server.parameters = [.init(key: "sslpassword", value: "hunter2")]
        var dumped = ""
        dump(fields, to: &dumped)
        for text in ["\(fields)", String(reflecting: fields), dumped, "\(fields.server.parameters)"] { #expect(!text.contains("hunter2")) }
    }

    @Test func randomTextNeverGivesAnInvalidConnection() {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("ab1:/@.,-[]% \"'\0\n?#;$(é😀\u{202E}")
        func text() -> String { String((0..<Int.random(in: 0...12, using: &generator)).compactMap { _ in alphabet.randomElement(using: &generator) }) }
        for _ in 0..<3000 {
            var fields = ConnectionFields()
            fields.server.kind = ServiceKind.allCases.randomElement(using: &generator) ?? .postgres
            (fields.name, fields.alias, fields.group) = (text(), text(), text())
            (fields.server.host, fields.server.port, fields.server.database, fields.server.sshHost) = (text(), text(), text(), text())
            fields.server.usesSSH = .random(using: &generator)
            fields.server.usesSRV = .random(using: &generator)
            (fields.server.file.path, fields.server.bigQuery.project, fields.server.bigQuery.dataset, fields.server.login[tokenOf: .d1]) = ("/" + text(), text(), text(), text())
            fields.server.tlsMode = .random(using: &generator) ? .disable : .verifyFull
            guard let config = fields.config(id: UUID(), among: ["a"]) else { continue }
            #expect(config.problem == nil)
            if config.serviceKind == .turso, config.password != nil { #expect(config.tls.mode == .verifyFull || config.hosts[0].isLoopback) }
            for host in config.hosts where !host.isSocket {
                #expect(!host.host.isEmpty && !host.host.hasPrefix("-") && !host.host.contains { $0.isWhitespace || "/@?#,".contains($0) })
                #expect((1...65535).contains(host.port))
            }
            #expect(ConnectionAlias.problem(with: config.alias, among: ["a"]) == nil)
            fields.server.change(to: ServiceKind.allCases.randomElement(using: &generator) ?? .mysql)
        }
    }
}

@Suite struct ConnectionFieldsTests {
    @Test func emptyFieldsAreGuessedFromTheHost() throws {
        var fields = ConnectionFields()
        #expect(fields.effectiveName == "PostgreSQL")
        #expect(fields.effectiveEnvironment == .development)
        fields.server.host = "db.shop-prod.example.com"
        fields.server.database = "shop"
        #expect(fields.effectiveEnvironment == .production)
        #expect(fields.effectiveName == "shop production")
        #expect(fields.effectiveAlias(among: ["shop-production"]) == "shop-production-2")
        let config = try #require(fields.config(id: UUID(), among: []))
        #expect(config.name == "shop production" && config.environment == .production && config.alias == "shop-production")
        #expect(config.agentAccess == .readOnly)
        fields.server.host = "localhost"
        #expect(fields.effectiveEnvironment == .local)
    }

    @Test func whatTheUserChoseWins() throws {
        var fields = ConnectionFields()
        fields.server.host = "db.shop-prod.example.com"
        fields.name = "  Mine "
        fields.environment = .staging
        fields.alias = "mine"
        fields.group = "  "
        let config = try #require(fields.config(id: UUID(), among: []))
        #expect(config.name == "Mine" && config.environment == .staging && config.alias == "mine" && config.group == nil)
    }

    @Test func aliasProblems() {
        var fields = ConnectionFields()
        fields.server.host = "db"
        for alias in ["Shop", "-shop", "shop db", "taken"] {
            fields.alias = alias
            #expect(fields.problems(among: ["taken"])[.alias] != nil, "\(alias)")
            #expect(fields.config(id: UUID(), among: ["taken"]) == nil)
        }
    }
}

/// What the form cannot read, and must not lose.
@Suite struct HiddenFieldsTests {
    @Test func savingKeepsWhatTheFormDoesNotShow() throws {
        var config = makeConnection("Shop")
        config.limits = QueryLimits(bytesPerQuery: 7)
        config.tls = TLSConfig(mode: .verifyFull, clientIdentity: ClientIdentity(format: .pem, certificate: Data([1])))
        #expect(ConnectionFields(config).config(id: config.id, among: []) == config)
    }
}
