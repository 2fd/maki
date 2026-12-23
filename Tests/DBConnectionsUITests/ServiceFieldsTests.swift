import DBCore
import Foundation
import Testing
@testable import DBConnectionsUI

@Suite struct ServiceFieldsTests {
    private static let project = BigQueryProject(project: "acme-analytics", dataset: "sales", location: "EU", billingProject: "acme-billing")
    private static let d1 = ConnectionService.d1(D1Database(accountID: Samples.account, databaseID: Samples.database))

    private static let connections: [ConnectionConfig] = {
        var several = makeConnection("several")
        several.hosts = [HostPort(host: "one", port: 5432), HostPort(host: "::1", port: 5433)]
        var socket = makeConnection("socket", host: "/cloudsql/acme:europe-west1:shop")
        socket.tls = TLSConfig(mode: .disable)
        var aurora = makeConnection("aurora", engine: .mysql, host: "shop.cluster-1.us-east-1.rds.amazonaws.com", password: nil)
        (aurora.authentication, aurora.tls) = (.awsIAM(AWSIdentity(profile: "prod", region: "us-east-1")), TLSConfig(mode: .verifyFull))
        var cloud = makeConnection("cloud", password: nil)
        (cloud.authentication, cloud.tls) = (.googleIAM(GoogleIdentity(account: "ada@example.com")), TLSConfig(mode: .verifyCA, caCertificatePath: "/ca.pem"))
        var mutual = makeConnection("mutual")
        mutual.tls = TLSConfig(mode: .verifyFull, clientIdentity: ClientIdentity(format: .pem, certificate: Data(Samples.certificate.utf8), privateKey: Data(Samples.encryptedKey.utf8),
                                                                                 passphrase: Samples.passphrase))
        mutual.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        var encrypted = makeService("encrypted", .libSQL, host: HostPort(host: "shop-acme.turso.io", port: 443), token: "a.b.c")
        encrypted.options = ["remote_encryption_key": "c2VjcmV0"]
        encrypted.agentCredentials = AgentCredentials(password: "d.e.f")
        var warehouse = makeService("warehouse", .bigQuery(project), authentication: .google(GoogleCredentials(source: .serviceAccount(Samples.serviceAccount))))
        warehouse.limits = QueryLimits(bytesPerQuery: 3 << 40)
        warehouse.agentCredentials = AgentCredentials(authentication: .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: Samples.reader)))
        return [
            several, socket, aurora, cloud, mutual, encrypted, warehouse,
            makeService("notes", .file(SQLiteFile(path: "/Users/ada/My notes.db", isReadOnly: true, isImmutable: true))),
            makeService("edge", d1, token: Samples.token),
            makeService("local", .libSQL, host: HostPort(host: "127.0.0.1", port: 8080), tls: .disable),
            makeService("adc", .bigQuery(BigQueryProject(project: "example.com:acme")),
                        authentication: .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: Samples.reader, quotaProject: "acme-quota"))),
        ]
    }()

    @Test(arguments: connections)
    func aSavedConnectionSurvivesTheForm(_ connection: ConnectionConfig) throws {
        let fields = ConnectionFields(connection)
        #expect(fields.problems(among: []) == [:])
        #expect(try #require(fields.config(id: connection.id, among: [])) == connection)
        var dumped = ""
        dump(fields, to: &dumped)
        for secret in ["agent-secret", Samples.token, Samples.passphrase, "c2VjcmV0", "MIG"] { #expect(!dumped.contains(secret) && !"\(fields)".contains(secret)) }
    }

    @Test func aLoginWithIAMStoresNoPassword() throws {
        var fields = ServerFields(makeConnection("shop"))
        fields.tlsMode = .verifyFull
        fields.login.method = .awsIAM
        let config = try #require(fields.apply(to: makeConnection("shop")))
        #expect(config.password == nil && config.username == "ada" && config.authentication == .awsIAM(AWSIdentity()))
        // The one that was typed comes back with the other way to log in.
        fields.login.method = .password
        #expect(fields.apply(to: makeConnection("shop"))?.password == "hunter2")
    }

    /// With the ones that macOS trusts and without the name, anybody could be the server.
    @Test func checkingOnlyTheCertificateNeedsItsAuthority() {
        var fields = ServerFields(makeConnection("shop"))
        fields.tlsMode = .verifyCA
        #expect(fields.problems[.caCertificate]?.contains("Choose the CA certificate of the server") == true)
        fields.host = "shop.c7tj4example.us-east-1.rds.amazonaws.com"
        #expect(fields.problems[.caCertificate] == nil, "the ones of Amazon come with the app")
        (fields.host, fields.caCertificatePath) = ("db.example.com", "/ca.pem")
        #expect(fields.problems[.caCertificate] == nil)
        (fields.tlsMode, fields.caCertificatePath) = (.verifyFull, "")
        #expect(fields.problems[.caCertificate] == nil)
    }

    @Test func aLoginWithIAMNeedsAServerThatProvesWhoItIs() {
        var fields = ServerFields(makeConnection("shop"))
        for method in [LoginFields.Method.awsIAM, .googleIAM] {
            fields.login.method = method
            for mode in TLSMode.allCases {
                fields.tlsMode = mode
                #expect((fields.problems[.tls] == nil) == (mode == .verifyFull), "\(method) \(mode)")
            }
        }
        (fields.tlsMode, fields.caCertificatePath) = (.verifyCA, "/instance.pem")
        #expect(fields.problems.isEmpty, "each instance of Cloud SQL has an authority of its own")
        fields.login.method = .awsIAM
        #expect(fields.problems[.tls] != nil)
        fields.login.username = ""
        for (field, text) in [(LoginField.profile, "file://secret"), (.region, "a b")] {
            fields.login.profile = field == .profile ? text : ""
            fields.login.region = field == .region ? text : ""
            #expect(fields.problems[.login(field)] != nil && fields.problems[.username] != nil)
        }
        fields.host = "/tmp"
        #expect(fields.problems[.host]?.contains("IAM") == true)
    }

    // MARK: Hosts and sockets (PG-2)

    @Test func severalServersOfPostgreSQL() {
        var fields = ServerFields()
        fields.host = "one, two:6000,[::1], fe80::1"
        #expect(fields.hosts == [HostPort(host: "one", port: 5432), HostPort(host: "two", port: 6000), HostPort(host: "::1", port: 5432), HostPort(host: "fe80::1", port: 5432)])
        fields.port = "5433"
        #expect(fields.hosts?.map(\.port) == [5433, 6000, 5433, 5433])
        for text in ["one,,two", "one,", "one,two:0", "one,/tmp", "one,[YOUR-HOST]", "[YOUR-HOST]"] {
            fields.host = text
            #expect(fields.problems[.host] != nil, "\(text)")
        }
        fields.kind = .mysql
        fields.host = "one,two"
        #expect(fields.problems[.host] != nil)
        fields.kind = .postgres
        fields.change(to: .mysql)
        #expect(fields.host == "one" && fields.port == "5433")
    }

    @Test func aSocketNeedsNoTLS() throws {
        for kind in [ServiceKind.postgres, .mysql] {
            var fields = ServerFields()
            (fields.kind, fields.host, fields.usesSSH) = (kind, " /tmp/db.sock ", true)
            let config = try #require(fields.apply(to: makeConnection("x")))
            #expect(config.hosts == [HostPort(host: "/tmp/db.sock", port: kind.defaultPort ?? 0)] && config.tls.mode == .disable && config.ssh == nil)
            fields.host = "/" + String(repeating: "a", count: 200)
            #expect(fields.problems[.host] != nil)
        }
        var fields = ServerFields()
        (fields.kind, fields.host) = (.redis, "/tmp/redis.sock")
        #expect(fields.problems[.host] != nil)
    }

    // MARK: SQLite

    @Test(arguments: [("", false), ("shop.db", false), ("/a\0.db", false), ("/tmp/key.json", false), ("/tmp/shop.db-wal", false), ("/tmp/", false),
                      ("~/shop.db", true), ("/tmp/no ending", true), (" /tmp/shop.db ", true)])
    func pathsOfFiles(_ path: String, _ isValid: Bool) {
        var fields = ServerFields()
        (fields.kind, fields.file.path) = (.sqlite, path)
        #expect((fields.problems[.file] == nil) == isValid)
        guard isValid, case .file(let file) = fields.apply(to: makeConnection("x"))?.service else { return }
        #expect(file.path.hasPrefix("/") && !file.path.hasSuffix(" "))
    }

    // MARK: D1 and Turso

    @Test func d1NeedsItsTwoIDsAndAToken() throws {
        var fields = ServerFields()
        fields.kind = .d1
        #expect(Set(fields.problems.keys) == [.accountID, .databaseID, .token])
        fields.d1 = D1Database(accountID: Samples.database, databaseID: "shop")
        fields.login[tokenOf: .d1] = Samples.token
        #expect(Set(fields.problems.keys) == [.accountID, .databaseID])
        fields.d1 = D1Database(accountID: " \(Samples.account) ", databaseID: Samples.database.uppercased())
        let config = try #require(fields.apply(to: makeConnection("x")))
        #expect(config.password == Samples.token && config.username == nil && config.hosts.isEmpty && config.database == nil && config.tls.mode == .disable)
    }

    @Test(arguments: ["cfk_0123456789012345678901234567890", "0123456789abcdef0123456789abcdef01234", "a b", "<token>", "é"])
    func badTokensAreRefusedWithoutRepeatingThem(_ token: String) throws {
        var fields = ServerFields()
        (fields.kind, fields.d1, fields.login[tokenOf: .d1]) = (.d1, D1Database(accountID: Samples.account, databaseID: Samples.database), token)
        let problem = try #require(fields.problems[.token])
        #expect(!problem.contains(token))
    }

    @Test func aTokenOnlyTravelsWithoutTLSToThisMac() throws {
        var fields = ConnectionFields()
        (fields.server.kind, fields.server.login[tokenOf: .turso], fields.server.tlsMode) = (.turso, "a.b.c", .disable)
        for (host, isSafe) in [("localhost", true), ("127.0.0.1", true), ("::1", true), ("example.com", false), ("0.0.0.0", false), ("host.docker.internal", false)] {
            fields.server.host = host
            #expect((fields.problems(among: [])[.tls] == nil) == isSafe, "\(host)")
        }
        fields.server.host = "example.com"
        fields.server.login[tokenOf: .turso] = ""
        #expect(fields.problems(among: []).isEmpty)
        #expect(fields.config(id: UUID(), among: [])?.hosts == [HostPort(host: "example.com", port: 80)])
        // The token of agents and the key of the database are secrets too.
        fields.hasAgentLogin = true
        fields.agentLogin[tokenOf: .turso] = "d.e.f"
        #expect(fields.problems(among: [])[.agentLogin(.token)] != nil)
        fields.hasAgentLogin = false
        (fields.server.usesEncryptionKey, fields.server.encryptionKey) = (true, "secret")
        #expect(fields.problems(among: [])[.tls] != nil)
        fields.server.tlsMode = .verifyFull
        #expect(fields.problems(among: []).isEmpty)
        fields.server.host = "shop-acme.turso.io"
        #expect(fields.problems(among: [])[.token] != nil, "the cloud of Turso always asks for one")
    }

    // MARK: BigQuery

    @Test func namesOfBigQuery() throws {
        var fields = ServerFields()
        fields.kind = .bigquery
        #expect(Set(fields.problems.keys) == [.project])
        fields.bigQuery = .init(project: "My project", dataset: "a", location: "EU", billingProject: "")
        #expect(Set(fields.problems.keys) == [.project])
        fields.bigQuery = .init(project: "acme", dataset: "acme.sales", location: "EU?x", billingProject: "a/b")
        #expect(Set(fields.problems.keys) == [.dataset, .location, .billingProject])
        fields.bigQuery = .init(project: " acme ", dataset: "", location: "", billingProject: "acme")
        #expect(fields.service == .bigQuery(BigQueryProject(project: "acme")))
        fields.login.method = .serviceAccountKey
        #expect(Set(fields.problems.keys) == [.login(.key)])
        fields.login.method = .gcloud
        fields.login.impersonates = true
        #expect(Set(fields.problems.keys) == [.login(.impersonatedAccount)])
        (fields.login.impersonatedAccount, fields.login.quotaProject) = ("ada@example.com", "a b")
        #expect(Set(fields.problems.keys) == [.login(.impersonatedAccount), .login(.quotaProject)])
        fields.login.impersonates = false
        fields.login.quotaProject = ""
        #expect(try #require(fields.apply(to: makeConnection("x"))).authentication == .google(GoogleCredentials(source: .authorizedUser)))
    }

    @Test(arguments: [("", nil), ("1", 1 << 30), ("0.5", 1 << 29), ("2,5", 5 << 29), ("1.024", 1_099_511_627), ("1024", 1 << 40)] as [(String, Int64?)])
    func validLimits(_ text: String, _ bytes: Int64?) {
        var limit = LimitFields()
        limit.amount = text
        #expect(limit.problem == nil && limit.limits?.bytesPerQuery == bytes)
    }

    @Test(arguments: ["0", "-1", "a", "1e9", ".", "1.2.3", "1,024", "1,500", "0.001", "9999999999", "99999999999999999999999", "٥", "∞"])
    func invalidLimits(_ text: String) {
        var fields = ConnectionFields()
        (fields.server.kind, fields.server.bigQuery.project, fields.limit.amount) = (.bigquery, "acme", text)
        #expect(Set(fields.problems(among: []).keys) == [.limit])
        #expect(fields.config(id: UUID(), among: []) == nil)
    }

    /// It is 1.5 for some people and 1500 for others, and one of the two costs a thousand times more.
    @Test func aSizeThatCanBeTwoIsExplained() {
        var limit = LimitFields()
        limit.amount = "1,500"
        #expect(limit.problem?.contains("1500 or 1.500") == true && limit.limits == nil)
    }

    @Test(arguments: [7, 0, -5, (1 << 40) + 1, Int64.max] as [Int64])
    func aStoredLimitStaysAsItIsUntilItChanges(_ bytes: Int64) {
        var limit = LimitFields(QueryLimits(bytesPerQuery: bytes))
        #expect(limit.problem == nil && limit.limits?.bytesPerQuery == bytes && limit.maximumBytes == max(0, bytes))
        limit.amount = ""
        #expect(limit.limits == nil && limit.maximumBytes == QueryLimits.defaultBytesPerQuery)
    }

    // MARK: Another service

    @Test func aLookAtAnotherServiceLosesNothing() throws {
        let original = ServerFields(makeConnection("shop", port: 5433))
        for kind in ServiceKind.allCases where kind.engine != .mongodb {
            var fields = original
            fields.change(to: kind)
            if kind.usesToken { #expect(fields.login[tokenOf: kind].isEmpty, "a password is not a token") }
            fields.change(to: .postgres)
            #expect(fields == original, "\(kind)")
        }
    }

    @Test func tursoNeverStartsWithoutTLS() {
        for mode in TLSMode.allCases {
            var fields = ServerFields()
            fields.tlsMode = mode
            fields.change(to: .turso)
            #expect(fields.tlsMode == .verifyFull)
        }
    }

    // MARK: Logins of agents (D13)

    @Test func agentsNeedALoginThatIsNotTheOneOfTheUser() throws {
        var fields = ConnectionFields(makeConnection("Shop"))
        fields.hasAgentLogin = true
        #expect(Set(fields.problems(among: []).keys) == [.agentLogin(.username)])
        (fields.agentLogin.username, fields.agentLogin.password) = ("ada", "hunter2")
        #expect(fields.problems(among: [])[.agentLogin(.username)]?.contains("you log in") == true)
        fields.agentLogin.username = "agent"
        #expect(fields.config(id: UUID(), among: [])?.agentCredentials == AgentCredentials(username: "agent", password: "hunter2"))
        fields.agentLogin.method = .awsIAM
        #expect(fields.problems(among: [])[.agentLogin(.username)]?.contains("TLS") == true, "a password of IAM needs a server that proves who it is")
        fields.hasAgentLogin = false
        #expect(fields.config(id: UUID(), among: [])?.agentCredentials == nil)
    }

    @Test func servicesWithoutUsersHaveNoLoginOfAgents() {
        for kind in [ServiceKind.sqlite, .memcached] {
            var fields = ConnectionFields()
            (fields.server.kind, fields.server.host, fields.server.file.path, fields.hasAgentLogin) = (kind, "cache", "/tmp/shop.db", true)
            #expect(fields.problems(among: []).isEmpty)
            #expect(fields.config(id: UUID(), among: [])?.agentCredentials == nil)
            #expect(AgentLoginGuide(for: fields) == nil)
        }
    }

    @Test func anotherServerNeverGetsTheSecretsOfThisOne() {
        var fields = ConnectionFields(Self.connections[4])
        #expect(fields.hasAgentLogin && !fields.server.certificate.isEmpty)
        var other = makeConnection("same", password: "new")
        let isKept = fields.take(other)
        #expect(isKept && fields.hasAgentLogin && !fields.server.certificate.isEmpty, "the same server keeps them")
        other.hosts = [HostPort(host: "evil.example.com", port: 5432)]
        let isKeptElsewhere = fields.take(other)
        #expect(!isKeptElsewhere && !fields.hasAgentLogin && fields.agentLogin == LoginFields() && fields.server.certificate.isEmpty)

        var turso = ConnectionFields(Self.connections[5])
        turso.take(makeService("other", .libSQL, host: HostPort(host: "evil.example.com", port: 443)))
        #expect(turso.server.login[tokenOf: .turso].isEmpty && !turso.server.usesEncryptionKey && !turso.hasAgentLogin)
    }

    @Test(arguments: ServiceKind.allCases)
    func theGuideOfEachServiceSaysHowToReadOnly(_ kind: ServiceKind) throws {
        var fields = ConnectionFields()
        fields.server.kind = kind
        guard let guide = AgentLoginGuide(for: fields) else { #expect(!kind.hasLogin); return }
        #expect(guide.command != nil || guide.link != nil)
        #expect("\(guide.text) \(guide.command ?? "")".lowercased().contains("read"))
        #expect(guide.link.map { $0.url.scheme == "https" } ?? true)
    }

    @Test func theCommandsHaveNothingThatWasNotTypedByUs() throws {
        var fields = ConnectionFields()
        fields.server.kind = .mysql
        for (database, isPlain) in [("shop_2", true), ("a`; DROP DATABASE x; --", false), ("é", false), (String(repeating: "a", count: 65), false), ("", false)] {
            fields.server.database = database
            let command = try #require(AgentLoginGuide(for: fields)?.command)
            #expect(command.contains(isPlain ? "`\(database)`" : "`<database>`"))
            #expect(!command.contains("DROP"))
        }
        fields.server.host = "aws.connect.psdb.cloud"
        let planetScale = try #require(AgentLoginGuide(for: fields))
        #expect(planetScale.command == nil && planetScale.text.contains("cannot run anything"), "no login makes its transactions confirm that they only read")
        (fields.server.kind, fields.server.host) = (.mongodb, "shop.ab1cd.mongodb.net")
        #expect(AgentLoginGuide(for: fields)?.text.contains("Atlas") == true)
    }

    /// The user of agents has to be where their sessions look it up.
    @Test(arguments: [
        ("mongodb://ada:pw@db.internal:27017/shop", "shop"), ("mongodb://ada:pw@db.internal:27017", "admin"), ("mongodb://ada:pw@db.internal/shop?authSource=admin", "admin"),
        ("mongodb://ada:pw@db.internal/shop?authSource=app-users", "app-users"), ("mongodb://ada:pw@db.internal/shop?AUTHSOURCE=users", "users"),
        ("mongodb://db.internal/shop?authSource=$external&authMechanism=MONGODB-X509&tls=true", "admin"),
        ("mongodb://ada:pw@db.internal/shop?authSource=a%22)%3Bdb.dropDatabase()", "<database>"),
    ])
    func theUserOfMongoGoesWhereItIsLookedUp(_ text: String, _ database: String) throws {
        var fields = ConnectionFields()
        fields.take(try ConnectionStringParser.parse(text).config)
        let command = try #require(AgentLoginGuide(for: fields)?.command)
        #expect(command.hasPrefix("db.getSiblingDB(\"\(database)\").createUser(") && command.contains("{ role: \"readAnyDatabase\", db: \"admin\" }"))
        #expect(!command.contains("dropDatabase"))
        guard database != "<database>" else { return }
        fields.hasAgentLogin = true
        (fields.agentLogin.username, fields.agentLogin.password) = ("agent_reader", "x")
        let config = try #require(fields.config(id: UUID(), among: []))
        #expect(config.forSession(.agent(readOnly: true)).authenticationDatabase == database)
    }
}

@Suite struct CertificateFieldsTests {
    private let certificate = Data(Samples.certificate.utf8), key = Data(Samples.key.utf8), encrypted = Data(Samples.encryptedKey.utf8)

    @Test func oneFileWithBoth() throws {
        var fields = CertificateFields()
        try fields.add([certificate + Data("\n".utf8) + key])
        #expect(fields.identity == ClientIdentity(format: .pem, certificate: certificate + Data("\n".utf8) + key))
        #expect(fields.summary?.name == "ada@example.com" && fields.problem == nil && fields.problemOfPassphrase == nil)
        #expect(try #require(fields.summary?.expiration) > .now)
        #expect(CertificateFields(fields.identity) == fields)
    }

    @Test func twoFilesInAnyOrder() throws {
        for files in [[certificate, key], [key, certificate]] {
            var together = CertificateFields(), apart = CertificateFields()
            try together.add(files)
            try apart.add([files[0]])
            #expect(apart.identity == nil && apart.problem != nil)
            try apart.add([files[1]])
            #expect(together.identity == ClientIdentity(format: .pem, certificate: certificate, privateKey: key))
            #expect(apart.identity == together.identity && apart.problem == nil)
        }
    }

    @Test func aNewCertificateDoesNotKeepTheKeyOfTheOldOne() throws {
        var fields = CertificateFields()
        try fields.add([certificate, key])
        try fields.add([certificate])
        #expect(fields.identity == nil && fields.problem?.contains("private key") == true)
    }

    @Test func encryptedKeysAskForTheirPassphrase() throws {
        var fields = CertificateFields()
        try fields.add([certificate, encrypted])
        #expect(fields.isEncrypted && fields.problemOfPassphrase != nil)
        fields.passphrase = Samples.passphrase
        #expect(fields.problemOfPassphrase == nil && fields.identity?.passphrase == Samples.passphrase)
        #expect(CertificateFields(fields.identity).problemOfPassphrase == nil)
        try fields.add([Samples.pkcs12])
        #expect(fields.identity?.format == .pkcs12 && fields.identity?.certificate == Samples.pkcs12 && fields.isEncrypted)
        #expect(fields.passphrase.isEmpty && fields.problemOfPassphrase == nil, "some have none, and only opening it can tell")
    }

    @Test func derFilesAreToldApart() throws {
        func content(_ pem: String) throws -> Data {
            try #require(Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-") }.joined()))
        }
        var fields = CertificateFields()
        try fields.add([content(Samples.certificate), content(Samples.key)])
        #expect(fields.identity?.format == .pem && fields.summary?.name == "ada@example.com" && !fields.isEncrypted)
        try fields.add([content(Samples.certificate), content(Samples.encryptedKey)])
        #expect(fields.isEncrypted)
    }

    @Test(arguments: [Data(), Data("hello".utf8), Data([0x30]), Data([0x30, 0x82]), Data([0x30, 0xFF, 0x02]), Data([0x30, 0x03, 0x02, 0x01, 0x07]),
                      Data("-----BEGIN PUBLIC KEY-----\nAA==\n-----END PUBLIC KEY-----".utf8), Data(repeating: 0x2D, count: (1 << 20) + 1)])
    func otherFilesChangeNothing(_ data: Data) throws {
        var fields = CertificateFields()
        try fields.add([certificate, key])
        let before = fields
        #expect(throws: DBError.self) { try fields.add([data]) }
        #expect(fields == before)
    }
}
