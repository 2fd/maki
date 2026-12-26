import DBCore
import Foundation
import Testing

/// Connections that are not a server with hosts (D12), and what every connection gained with them.
@Suite struct ConnectionServiceTests {
    static let file = ConnectionConfig(name: "Notes", engine: .sqlite, service: .file(SQLiteFile(path: "/Users/ada/notes.db")))
    static let d1 = ConnectionConfig(name: "Edge", engine: .sqlite, password: "example-token", service: .d1(D1Database(accountID: "acc0unt", databaseID: "d4tabase")))
    static let turso = ConnectionConfig(name: "Bookings", engine: .sqlite, hosts: [HostPort(host: "bookings.turso.io", port: 443)], password: "example-token", service: .libSQL)
    static let bigQuery = ConnectionConfig(name: "Sales", engine: .bigquery, service: .bigQuery(BigQueryProject(project: "sales-prod", dataset: "shop", location: "EU")))
    static let server = ConnectionConfig(name: "Shop", engine: .postgres, hosts: [HostPort(host: "db.acme.io", port: 5432)], username: "ada", password: "hunter2", database: "shop")

    /// Every field has a value.
    static let full: ConnectionConfig = {
        var config = server
        config.ssh = SSHConfig(host: "bastion", port: 22, username: "deploy", identityFile: "/key")
        config.tls = TLSConfig(mode: .verifyFull, caCertificatePath: "/ca.pem", clientIdentity: identity)
        config.group = "Shop"
        config.service = .libSQL
        config.authentication = .google(GoogleCredentials(source: .serviceAccount(key), impersonatedAccount: "reader@sales.iam.gserviceaccount.com", quotaProject: "quota-project"))
        config.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret", authentication: .awsIAM(AWSIdentity(profile: "prod", region: "eu-west-1")))
        config.limits = QueryLimits(bytesPerQuery: 5)
        config.approvalDuration = .hour1
        return config
    }()
    static let key = ServiceAccountKey(email: "app@sales.iam.gserviceaccount.com", keyID: "k3y1d", privateKey: "PRIVATE-KEY-TEXT")
    static let identity = ClientIdentity(format: .pem, certificate: Data("CERTIFICATE-TEXT".utf8), privateKey: Data("KEY-TEXT".utf8), passphrase: "pass-phrase")

    // MARK: Endpoint

    @Test func theEndpointSaysWhereItGoes() {
        #expect(Self.server.endpoint == .servers([HostPort(host: "db.acme.io", port: 5432)], usesSRV: false))
        #expect(Self.file.endpoint == .file(SQLiteFile(path: "/Users/ada/notes.db")))
        #expect(Self.d1.endpoint == .d1(D1Database(accountID: "acc0unt", databaseID: "d4tabase")))
        #expect(Self.turso.endpoint == .libSQL(HostPort(host: "bookings.turso.io", port: 443)))
        #expect(Self.bigQuery.endpoint == .bigQuery(BigQueryProject(project: "sales-prod", dataset: "shop", location: "EU")))
        #expect([Self.server, Self.file, Self.d1, Self.turso, Self.bigQuery].map(\.serviceKind) == [.postgres, .sqlite, .d1, .turso, .bigquery])
        #expect([Self.file, Self.d1, Self.bigQuery].allSatisfy { $0.primaryHost == nil })
        #expect([Self.server, Self.file, Self.d1, Self.turso, Self.bigQuery].map(\.hasDatabases) == [true, false, false, false, false])
    }

    @Test func everyKindHasItsEngine() {
        #expect(Set(ServiceKind.allCases.map(\.engine)) == Set(Engine.allCases))
        #expect(Engine.allCases.allSatisfy { $0.serviceKind.engine == $0 })
        #expect(Set(ServiceKind.allCases.map(\.displayName)).count == ServiceKind.allCases.count)
        #expect(ServiceKind.allCases.filter { $0.defaultPort == nil } == [.sqlite, .d1, .bigquery])
    }

    @Test func placesAreShortForPeople() {
        #expect(Self.server.placeName == "db.acme.io" && Self.server.placeDetail == "db.acme.io:5432")
        #expect(Self.file.placeName == "notes.db" && Self.file.placeDetail == "/Users/ada/notes.db")
        #expect(Self.turso.placeName == "bookings.turso.io" && Self.bigQuery.placeName == "sales-prod.shop" && Self.bigQuery.placeDetail == "sales-prod.shop, EU")
    }

    /// The name alone would hide who gets the login.
    @Test func theAddressOfAHostIsInSight() {
        var config = Self.server
        for name in ["hostaddr", "host_addr", "HostAddr"] {
            config.options = [name: " 203.0.113.6 "]
            #expect(config.hostAddresses == ["203.0.113.6"])
            #expect(config.placeName == "db.acme.io (203.0.113.6)" && config.placeDetail == "db.acme.io:5432 (203.0.113.6)")
        }
        config.hosts.append(HostPort(host: "db2.acme.io", port: 6000))
        config.options = ["hostaddr": ",2001:db8::1"]
        #expect(config.placeName == "db.acme.io" && config.placeDetail == "db.acme.io:5432, db2.acme.io:6000 (2001:db8::1)")
        config.options = ["hostaddr": "db.acme.io,not \u{202E}an address"]
        #expect(config.placeDetail == "db.acme.io:5432, db2.acme.io:6000", "the driver takes neither")
        config.options = ["hostaddr": "10.0.0.1", "host-addr": "10.0.0.2"]
        #expect(config.hostAddresses == ["10.0.0.1", "10.0.0.2"], "with two, no other place is the same")
        config.hosts = (1...40).map { HostPort(host: "h\($0)", port: 1) }
        #expect(config.placeDetail.hasSuffix("h5:1 and 35 more"))
        config.engine = .mysql
        #expect(config.hostAddresses.isEmpty, "only PostgreSQL uses it")
    }

    // MARK: Problems

    @Test func completeConnectionsHaveNoProblem() {
        for config in [Self.server, Self.file, Self.d1, Self.turso, Self.bigQuery] { #expect(config.problem == nil, "\(config)") }
    }

    @Test(arguments: [
        (ConnectionService.file(SQLiteFile(path: "")), ConnectionProblem.missingFile), (.file(SQLiteFile(path: "notes.db")), .relativePath),
        (.file(SQLiteFile(path: "file:/notes.db")), .relativePath), (.d1(D1Database(accountID: "", databaseID: "b")), .missingAccount),
        (.d1(D1Database(accountID: "a", databaseID: "")), .missingDatabaseID), (.bigQuery(BigQueryProject(project: "")), .missingProject),
    ])
    func saysWhatIsMissing(_ service: ConnectionService, _ problem: ConnectionProblem) {
        let config = ConnectionConfig(name: "x", engine: service.engine, service: service)
        #expect(config.problem == problem)
        #expect(!problem.localizedDescription.isEmpty)
    }

    @Test func hostsAreOnlyMissingWhereTheyAreNeeded() {
        var config = Self.server
        config.hosts = []
        #expect(config.problem == .missingHost)
        config = Self.turso
        config.hosts = []
        #expect(config.problem == .missingHost && config.endpoint == .servers([], usesSRV: false))
        config.hosts = [HostPort(host: "a", port: 1), HostPort(host: "b", port: 1)]
        #expect(config.problem == .tooManyHosts)
    }

    @Test func aServiceOfAnotherEngineIsRefused() {
        var config = Self.server
        config.service = .file(SQLiteFile(path: "/a.db"))
        #expect(config.problem == .wrongService)
        config = Self.file
        config.service = nil
        #expect(config.problem == .wrongService)
        config.hosts = [HostPort(host: "db.acme.io", port: 1)]
        #expect(config.problem == .wrongService)
        config = Self.bigQuery
        config.engine = .sqlite
        #expect(config.problem == .wrongService)
    }

    // MARK: Same place, same login

    /// What an open session and staged changes are good for. A field that nobody put in one of the lists fails here.
    @Test func everyFieldIsOfThePlaceOfTheLoginOrOfTheApp() throws {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.full)) as? [String: Any]
        let place: Set = ["engine", "hosts", "usesSRV", "service", "database", "ssh", "options"]
        let login: Set = ["username", "password", "authentication", "tls", "agentCredentials"]
        let app: Set = ["id", "name", "environment", "color", "group", "alias", "agentAccess", "safeMode", "limits", "approvalDuration"]
        #expect(Set(try #require(encoded).keys) == place.union(login).union(app))
    }

    @Test func twoFilesAreNotTheSamePlace() {
        var other = Self.file
        other.service = .file(SQLiteFile(path: "/Users/ada/other.db"))
        #expect(!other.isSameTarget(as: Self.file) && other.hasSameLogin(as: Self.file))
        other.service = .file(SQLiteFile(path: "/Users/ada/notes.db", isImmutable: true))
        #expect(!other.isSameTarget(as: Self.file))
        other.takeTarget(of: Self.file)
        #expect(other.isSameTarget(as: Self.file))

        var database = Self.d1
        database.service = .d1(D1Database(accountID: "acc0unt", databaseID: "another"))
        #expect(!database.isSameTarget(as: Self.d1))
        var project = Self.bigQuery
        project.service = .bigQuery(BigQueryProject(project: "sales-prod", dataset: "shop", location: "EU", billingProject: "payer"))
        #expect(!project.isSameTarget(as: Self.bigQuery))
    }

    @Test func thePlaceOfAServerIsWhatItWas() {
        let changes: [(inout ConnectionConfig) -> Void] = [
            { $0.hosts[0].port = 1 }, { $0.hosts.append(HostPort(host: "b", port: 1)) }, { $0.usesSRV = true }, { $0.database = "other" },
            { $0.ssh = SSHConfig(host: "bastion") }, { $0.options = ["a": "b"] }, { $0.engine = .mysql },
        ]
        for change in changes {
            var other = Self.server
            change(&other)
            #expect(!other.isSameTarget(as: Self.server))
            other.takeTarget(of: Self.server)
            #expect(other == Self.server)
        }
        var renamed = Self.server
        renamed.name = "New"
        #expect(renamed.isSameTarget(as: Self.server) && renamed.hasSameLogin(as: Self.server))
    }

    @Test func anotherCertificateOrAccountIsAnotherLogin() {
        let changes: [(inout ConnectionConfig) -> Void] = [
            { $0.username = "x" }, { $0.password = nil }, { $0.authentication = .awsIAM(AWSIdentity()) }, { $0.tls.mode = .disable }, { $0.tls.clientIdentity = Self.identity },
        ]
        for change in changes {
            var other = Self.server
            change(&other)
            #expect(!other.hasSameLogin(as: Self.server) && other.isSameTarget(as: Self.server))
            other.takeLogin(of: Self.server)
            #expect(other == Self.server)
        }
    }

    // MARK: Login of agents (D13)

    @Test func agentsLogInWithTheirOwnCredentials() {
        var config = Self.server
        config.authentication = .googleIAM(GoogleIdentity(account: "ada@acme.io"))
        config.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        let agent = config.forSession(.agent(readOnly: true)), user = config.forSession(.interactive(readOnly: true))
        #expect((agent.username, agent.password) == ("agent", "agent-secret") && agent.authentication == nil)
        #expect((user.username, user.password) == ("ada", "hunter2") && user.authentication == config.authentication)
        // No driver gets the other login.
        #expect(agent.agentCredentials == nil && user.agentCredentials == nil)
        #expect(agent.isSameTarget(as: config))
    }

    @Test func whatTheirCredentialsLackIsNotTakenFromTheUser() {
        var config = Self.server
        config.authentication = .awsIAM(AWSIdentity(profile: "admin"))
        config.agentCredentials = AgentCredentials()
        let agent = config.forSession(.agent(readOnly: false))
        #expect(agent.username == nil && agent.password == nil && agent.authentication == nil)
    }

    /// The certificate of `MONGODB-X509` is the login of the user, and the server would not even look at the password of the agents.
    @Test func theCertificateThatIsTheLoginOfTheUserIsNotForThem() {
        var config = ConnectionConfig(name: "Atlas", engine: .mongodb, hosts: [HostPort(host: "db.acme.io", port: 27017)], tls: TLSConfig(mode: .verifyFull, clientIdentity: Self.identity),
                                      options: ["authMechanism": "MONGODB-X509", "AuthSource": "$external", "replicaSet": "rs0"])
        config.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        let agent = config.forSession(.agent(readOnly: true))
        #expect(agent.tls == TLSConfig(mode: .verifyFull) && agent.options == ["authSource": "admin", "replicaSet": "rs0"])
        #expect(config.forSession(.interactive(readOnly: true)).tls.clientIdentity == Self.identity)
        // Without it, the certificate only says which computer connects.
        config.options = ["authSource": "app"]
        #expect(config.forSession(.agent(readOnly: true)).tls.clientIdentity == Self.identity && config.forSession(.agent(readOnly: true)).options == config.options)
        // Without a login of their own, they use the one of the user.
        config.options = ["authMechanism": "MONGODB-X509"]
        config.agentCredentials = nil
        #expect(config.forSession(.agent(readOnly: true)) == config)
    }

    @Test func withoutThemTheyLogInAsTheUser() {
        #expect(Self.server.forSession(.agent(readOnly: true)) == Self.server)
        #expect(Self.server.forSession(.interactive(readOnly: false)) == Self.server)
    }

    @Test(arguments: [(nil, 1 << 30), (5, 5), (0, 0), (-1, 0), (Int64.min, 0), (1 << 40, 1 << 40)] as [(Int64?, Int64)])
    func theLimitOfBytesIsNeverMissing(_ stored: Int64?, _ limit: Int64) {
        var config = Self.bigQuery
        config.limits = QueryLimits(bytesPerQuery: stored)
        #expect(config.maximumBytesPerQuery == limit)
        config.limits = nil
        #expect(config.maximumBytesPerQuery == QueryLimits.defaultBytesPerQuery)
    }

    // MARK: Storage and secrets

    @Test func everyFieldSurvivesTheVault() throws {
        for config in [Self.full, Self.file, Self.d1, Self.turso, Self.bigQuery, Self.server] {
            #expect(try JSONDecoder().decode(ConnectionConfig.self, from: JSONEncoder().encode(config)) == config)
        }
    }

    /// The first version of the app wrote no other key, and has to read what this one writes for the same connection.
    @Test func aPlainServerIsStoredAsBefore() throws {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.server)) as? [String: Any]
        #expect(Set(try #require(encoded).keys) == ["id", "name", "engine", "hosts", "usesSRV", "username", "password", "database", "tls", "options", "environment",
                                                    "color", "alias", "agentAccess", "safeMode"])
    }

    @Test func nothingPrintsASecret() {
        let secrets = ["hunter2", "agent-secret", "PRIVATE-KEY-TEXT", "CERTIFICATE-TEXT", "KEY-TEXT", "pass-phrase", "k3y1d"]
            + [Data("KEY-TEXT".utf8).base64EncodedString(), Data("CERTIFICATE-TEXT".utf8).base64EncodedString()]
        func printed(_ value: Any) -> String {
            var dumped = ""
            dump(value, to: &dumped)
            return "\(value) \(String(describing: value)) \(String(reflecting: value)) \(dumped)"
        }
        let values: [Any] = [Self.full, [Self.full], Optional(Self.full) as Any, Self.full.tls, Self.full.authentication as Any, Self.full.agentCredentials as Any,
                             Self.key, Self.identity, ParsedConnection(config: Self.full)]
        for value in values {
            let text = printed(value)
            for secret in secrets { #expect(!text.contains(secret), "\(type(of: value))") }
        }
    }
}
