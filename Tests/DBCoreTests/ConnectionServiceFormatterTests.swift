import DBCore
import Foundation
import Testing

/// "Copy connection string" for the services, and what the new forms of servers copy (CON-7).
@Suite("Connection string formatter: services")
struct ConnectionServiceFormatterTests {
    static let account = "0123456789abcdef0123456789abcdef", database = "11111111-2222-4333-8444-555555555555"
    static let serviceKey = GoogleCredentials(source: .serviceAccount(ServiceAccountKey(
        email: "reader@acme.iam.gserviceaccount.com", keyID: "k1", privateKey: "-----BEGIN PRIVATE KEY-----\nhunter2+/=\n-----END PRIVATE KEY-----\n")))

    private func string(_ config: ConnectionConfig, _ includePassword: Bool = true) -> String { ConnectionStringFormatter.string(from: config, includePassword: includePassword) }

    private static func bigQuery(_ place: BigQueryProject, _ credentials: GoogleCredentials) -> ConnectionConfig {
        ConnectionConfig(name: "x", engine: .bigquery, service: .bigQuery(place), authentication: .google(credentials))
    }

    static let configs: [ConnectionConfig] = [
        ConnectionConfig(name: "x", engine: .sqlite, service: .file(SQLiteFile(path: "/Users/ada/My Files/ñ 100%?#&=%41.db"))),
        ConnectionConfig(name: "x", engine: .sqlite, service: .file(SQLiteFile(path: "/Users/ada/a.db", isReadOnly: true, isImmutable: true))),
        ConnectionConfig(name: "x", engine: .sqlite, password: "cfut_hunter2/+=&", service: .d1(D1Database(accountID: account, databaseID: database))),
        ConnectionConfig(name: "x", engine: .sqlite, hosts: [HostPort(host: "shop.turso.io", port: 443)], password: "ey.hunter2.x", tls: TLSConfig(mode: .verifyFull),
                         options: ["remote_encryption_key": "hunter2="], service: .libSQL),
        ConnectionConfig(name: "x", engine: .sqlite, hosts: [HostPort(host: "db.acme.io", port: 8443)], password: "hunter2", tls: TLSConfig(mode: .verifyFull), service: .libSQL),
        ConnectionConfig(name: "x", engine: .sqlite, hosts: [HostPort(host: "::1", port: 80)], password: "hunter2", tls: TLSConfig(mode: .disable), service: .libSQL),
        bigQuery(BigQueryProject(project: "acme", dataset: "sales", location: "EU", billingProject: "payer"), GoogleCredentials(source: .authorizedUser)),
        bigQuery(BigQueryProject(project: "acme.io:shop"), GoogleCredentials(source: .authorizedUser, impersonatedAccount: "reader@acme.iam.gserviceaccount.com", quotaProject: "quota")),
        bigQuery(BigQueryProject(project: "acme", dataset: "sales"), serviceKey),
    ]

    @Test(arguments: configs)
    func roundTrip(_ config: ConnectionConfig) throws {
        let text = string(config), parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.missing.isEmpty, "\(parsed.notes)")
        #expect(parsed.config.service == config.service && parsed.config.engine == config.engine && parsed.config.hosts == config.hosts)
        #expect(parsed.config.password == config.password && parsed.config.authentication == config.authentication && parsed.config.options == config.options)
        #expect(parsed.config.tls.mode == config.tls.mode || !(config.service?.hasHost ?? true))
        #expect(string(parsed.config) == text)
    }

    @Test(arguments: configs)
    func secretsAreLeftOut(_ config: ConnectionConfig) throws {
        let text = string(config, false)
        #expect(!text.contains("hunter2") && !text.contains("%2B") && !text.isEmpty)
        #expect(text == string(config) || string(config).count > text.count)
        #expect(try ConnectionStringParser.parse(text).config.service == config.service)
    }

    @Test func forms() {
        #expect(string(Self.configs[1]) == "file:///Users/ada/a.db?mode=ro&immutable=1")
        #expect(string(Self.configs[2], false) == "d1://\(Self.account)/\(Self.database)")
        #expect(string(Self.configs[3], false) == "libsql://shop.turso.io")
        #expect(string(Self.configs[4]) == "libsql://db.acme.io:8443?authToken=hunter2")
        #expect(string(Self.configs[5], false) == "libsql://[::1]:80?tls=0")
        #expect(string(Self.configs[6]) == "bigquery://acme/sales?location=EU&billing_project_id=payer")
    }

    /// Without its key, a copy must not log in as the user of `gcloud`, who can do more.
    @Test func aCopyWithoutTheKeyAsksForIt() throws {
        let parsed = try ConnectionStringParser.parse(string(Self.configs[8], false))
        #expect(parsed.config.authentication == nil && parsed.missing == [.googleCredentials])
        let impersonated = Self.bigQuery(BigQueryProject(project: "acme"), GoogleCredentials(source: Self.serviceKey.source, impersonatedAccount: "reader@acme.iam.gserviceaccount.com", quotaProject: "q"))
        #expect(try ConnectionStringParser.parse(string(impersonated, false)).config.authentication == nil)
        #expect(try ConnectionStringParser.parse(string(impersonated)).config.authentication == impersonated.authentication)
    }

    @Test func socketsAndSeveralHosts() throws {
        for (text, copy) in [
            ("postgres://ana:pw@/shop?host=/cloudsql/a:us-east1:b", "postgresql://ana:pw@/shop?host=/cloudsql/a%3Aus-east1%3Ab"), ("psql -h /tmp -p 5433 -U ana", "postgresql://ana@/?host=/tmp&port=5433"),
            ("mysql -u ana -S /tmp/mysql.sock shop", "mysql://ana@/shop?socket=/tmp/mysql.sock"), ("postgres://a.acme.io,b.acme.io:6000/shop", "postgresql://a.acme.io:5432,b.acme.io:6000/shop"),
        ] {
            let config = try ConnectionStringParser.parse(text).config
            let formatted = string(config)
            #expect(formatted.replacing(":us-east1:", with: "%3Aus-east1%3A") == copy)
            let again = try ConnectionStringParser.parse(formatted).config
            #expect(again.hosts == config.hosts && again.username == config.username && again.database == config.database && again.tls == config.tls && again.options == config.options)
        }
    }

    @Test func aConnectionWithoutItsPlaceIsStillText() {
        var config = Self.configs[3]
        config.hosts = []
        #expect(string(config).isEmpty)
    }
}

@Suite("Pasted connections: hostile text")
struct ConnectionPasteHostileTests {
    @Test func hostileInputNeverCrashesNorHangs() {
        var generator = SplitMix(seed: 23)
        let pieces = [
            "psql ", "mysql ", "mongosh ", "redis-cli ", "sqlite3 ", "-h ", "-p", "--host=", "--uri ", "-u ", "$(", ")", "`", "\\", "\\\n", "'", "\"", " ", "\n", "=", ":", ";", "#", "{", "}", "[", "]", "[[",
            "d1_databases", "database_id", "\"type\":", "\"service_account\"", "TURSO_DATABASE_URL=", "TURSO_AUTH_TOKEN=", "CLOUDFLARE_DATABASE_ID=", "PGHOST=", "DB_HOST=", "DB_PORT=", "libsql://", "d1://",
            "bigquery://", "jdbc:", "https://", "api.cloudflare.com/", "x.turso.io", "file:", "sqlite:", "///", "~/", "/Users/", ".db", "%00", "%2F", "<", ">", "<password>", "a", "9", "é", "\0", "\u{202E}",
            "Data Source=", "type: bigquery", "acme:us-east1:main", "?", "&", "@", ",", "Action=connect", "X-Amz-",
        ]
        for _ in 0..<6_000 {
            let text = (0..<Int.random(in: 1...20, using: &generator)).map { _ in pieces.randomElement(using: &generator) ?? "" }.joined()
            guard let parsed = try? ConnectionStringParser.parse(text) else { continue }
            // What comes out can always be printed, copied and read again.
            let copy = ConnectionStringFormatter.string(from: parsed.config, includePassword: true)
            #expect(copy.isEmpty == (parsed.config.hosts.isEmpty && (parsed.config.service?.hasHost ?? true)), "\(text.debugDescription)")
            #expect(!parsed.config.hosts.contains { $0.host.hasPrefix("-") }, "\(text.debugDescription)")
            #expect((parsed.config.problem == nil) || !parsed.missing.isEmpty, "\(text.debugDescription)")
        }
    }

    @Test(arguments: [
        "https://", "http://a.turso.io/", "file://", "sqlite:", "$(", "`", "\"", "psql ", "psql -h a ", "psql\n", "-h a ", "A=1 ", "A=1\n", "AB_HOST=x\n", "{", "[", "{\"a\":", "[[d1_databases]]\n", "database_id = \"x\"\n",
        "d1_databases ", "a=b;", "=;", "type: bigquery\n", " type: bigquery\n", "\\\n", "readPreferenceTags=a&", "<a>", "}", ">", "Authorization: ", "a:us-east1:", "%2F", "*", "Data Source=/a;", "database_id{",
    ])
    func longTextIsFast(_ piece: String) {
        let clock = ContinuousClock()
        for prefix in ["", "psql ", "mongodb://h/?", "jdbc:bigquery://;", "libsql://a.turso.io/?", "{\"type\":\"database_id\",", "TURSO_DATABASE_URL="] {
            let text = prefix + String(repeating: piece, count: 60_000 / piece.utf8.count)
            let elapsed = clock.measure { _ = ConnectionStringParser.canParse(text) }
            #expect(elapsed < .seconds(3), "\(prefix)\(piece) took \(elapsed)")
        }
    }
}
