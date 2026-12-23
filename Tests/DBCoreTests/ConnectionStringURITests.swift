import DBCore
import Foundation
import Testing

/// Expected fields of a parsed connection; everything not listed must be `nil`, empty or the engine default.
struct Expected: Sendable {
    var text: String
    var engine: Engine
    var hosts: [String]
    var user: String?
    var password: String?
    var database: String?
    var tls: TLSMode
    var options: [String: String] = [:]
    var usesSRV = false

    init(_ text: String, _ engine: Engine, _ hosts: String..., user: String? = nil, password: String? = nil, database: String? = nil,
         tls: TLSMode, options: [String: String] = [:], usesSRV: Bool = false) {
        self.text = text
        self.engine = engine
        self.hosts = hosts
        self.user = user
        self.password = password
        self.database = database
        self.tls = tls
        self.options = options
        self.usesSRV = usesSRV
    }

    @discardableResult
    func check(sourceLocation: SourceLocation = #_sourceLocation) throws -> ParsedConnection {
        let parsed = try ConnectionStringParser.parse(text)
        let config = parsed.config
        #expect(config.engine == engine, sourceLocation: sourceLocation)
        #expect(config.hosts.map(\.description) == hosts, sourceLocation: sourceLocation)
        #expect(config.username == user, sourceLocation: sourceLocation)
        #expect(config.password == password, sourceLocation: sourceLocation)
        #expect(config.database == database, sourceLocation: sourceLocation)
        #expect(config.tls.mode == tls, sourceLocation: sourceLocation)
        #expect(config.options == options, sourceLocation: sourceLocation)
        #expect(config.usesSRV == usesSRV, sourceLocation: sourceLocation)
        #expect(ConnectionAlias.problem(with: config.alias) == nil, sourceLocation: sourceLocation)
        #expect(!config.name.isEmpty, sourceLocation: sourceLocation)
        #expect(ConnectionStringParser.canParse(text), sourceLocation: sourceLocation)
        return parsed
    }
}

func note(_ parsed: ParsedConnection, contains text: String) -> Bool { parsed.notes.contains { $0.contains(text) } }

@Suite("Connection strings: URIs")
struct ConnectionStringURITests {
    @Test(arguments: [
        Expected("postgres://ana:s3cret@db.acme.io:6543/shop", .postgres, "db.acme.io:6543", user: "ana", password: "s3cret", database: "shop", tls: .prefer),
        Expected("postgresql://ana:s3cret@db.acme.io/shop", .postgres, "db.acme.io:5432", user: "ana", password: "s3cret", database: "shop", tls: .prefer),
        Expected("cockroachdb://root@roach.acme.io:26257/bank", .postgres, "roach.acme.io:26257", user: "root", database: "bank", tls: .prefer),
        Expected("redshift://ana:x@wh.acme.io:5439/dw", .postgres, "wh.acme.io:5439", user: "ana", password: "x", database: "dw", tls: .prefer),
        Expected("mysql://root:pw@db.acme.io/shop", .mysql, "db.acme.io:3306", user: "root", password: "pw", database: "shop", tls: .prefer),
        Expected("mysql2://root:pw@db.acme.io/shop", .mysql, "db.acme.io:3306", user: "root", password: "pw", database: "shop", tls: .prefer),
        Expected("mariadb://root:pw@db.acme.io:3307/shop", .mysql, "db.acme.io:3307", user: "root", password: "pw", database: "shop", tls: .prefer),
        Expected("redis://cache.acme.io", .redis, "cache.acme.io:6379", tls: .disable),
        Expected("redis://cache.acme.io:6380/3", .redis, "cache.acme.io:6380", database: "3", tls: .disable),
        Expected("rediss://default:tok@cache.acme.io:6380/0", .redis, "cache.acme.io:6380", user: "default", password: "tok", database: "0", tls: .verifyFull),
        Expected("valkey://cache.acme.io", .redis, "cache.acme.io:6379", tls: .disable),
        Expected("valkeys://cache.acme.io", .redis, "cache.acme.io:6379", tls: .verifyFull),
        Expected("memcached://mc.acme.io:11212", .memcached, "mc.acme.io:11212", tls: .disable),
        Expected("memcache://mc.acme.io", .memcached, "mc.acme.io:11211", tls: .disable),
        Expected("mongodb://ana:pw@mongo.acme.io/shop", .mongodb, "mongo.acme.io:27017", user: "ana", password: "pw", database: "shop", tls: .disable),
        Expected("mongodb+srv://ana:pw@cluster0.ab1cd.mongodb.net/shop", .mongodb, "cluster0.ab1cd.mongodb.net:27017", user: "ana", password: "pw",
                 database: "shop", tls: .verifyFull, usesSRV: true),
    ])
    func schemes(_ expected: Expected) throws { try expected.check() }

    @Test(arguments: ["POSTGRES://ana@db.acme.io/shop", "Postgres://ana@db.acme.io/shop", "postgresql+asyncpg://ana@db.acme.io/shop",
                      "postgresql+psycopg2://ana@db.acme.io/shop"])
    func schemeVariants(_ text: String) throws {
        try Expected(text, .postgres, "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer).check()
    }

    @Test(arguments: [
        Expected("jdbc:postgresql://db.acme.io:5433/shop?user=ana&password=s3cret", .postgres, "db.acme.io:5433", user: "ana", password: "s3cret",
                 database: "shop", tls: .prefer),
        Expected("jdbc:mysql://db.acme.io/shop?user=ana&password=a%26b&useSSL=true&serverTimezone=UTC", .mysql, "db.acme.io:3306", user: "ana",
                 password: "a&b", database: "shop", tls: .require, options: ["serverTimezone": "UTC"]),
        Expected("jdbc:mariadb://localhost:3306/shop", .mysql, "localhost:3306", database: "shop", tls: .disable),
        Expected("jdbc:mysql://ana:pw@db.acme.io/shop", .mysql, "db.acme.io:3306", user: "ana", password: "pw", database: "shop", tls: .prefer),
        Expected("JDBC:postgresql://db.acme.io/shop?ssl=true", .postgres, "db.acme.io:5432", database: "shop", tls: .verifyFull),
    ])
    func jdbc(_ expected: Expected) throws { try expected.check() }

    @Test func jdbcPasswordParameterMayContainAnAtSign() throws {
        let parsed = try Expected("jdbc:postgresql://db.acme.io/shop?user=ana&password=p@ss", .postgres, "db.acme.io:5432", user: "ana",
                                  password: "p@ss", database: "shop", tls: .prefer).check()
        #expect(!note(parsed, contains: "more than one way"))
    }

    @Test(arguments: [
        Expected("postgres://ana@[::1]:5433/shop", .postgres, "[::1]:5433", user: "ana", database: "shop", tls: .disable),
        Expected("postgres://ana:pw@[2001:db8::7]/shop", .postgres, "[2001:db8::7]:5432", user: "ana", password: "pw", database: "shop", tls: .prefer),
        Expected("redis://[fe80::1%25en0]:6379", .redis, "[fe80::1%en0]:6379", tls: .disable),
        Expected("redis://:pw@[::ffff:10.0.0.1]", .redis, "[::ffff:10.0.0.1]:6379", password: "pw", tls: .disable),
        Expected("postgres://ana@::1/shop", .postgres, "[::1]:5432", user: "ana", database: "shop", tls: .disable),
        Expected("mongodb://[::1]:27017,[::1]:27018/shop", .mongodb, "[::1]:27017", "[::1]:27018", database: "shop", tls: .disable),
    ])
    func ipv6(_ expected: Expected) throws { try expected.check() }

    @Test func multipleMongoHosts() throws {
        try Expected("mongodb://ana:pw@a.acme.io:27017,b.acme.io:27018,c.acme.io/shop?replicaSet=rs0&authSource=admin", .mongodb,
                     "a.acme.io:27017", "b.acme.io:27018", "c.acme.io:27017", user: "ana", password: "pw", database: "shop", tls: .disable,
                     options: ["replicaSet": "rs0", "authSource": "admin"]).check()
    }

    @Test func otherEnginesKeepOnlyTheFirstHost() throws {
        let parsed = try Expected("postgres://ana@a.acme.io:5433,b.acme.io:5434/shop", .postgres, "a.acme.io:5433", user: "ana", database: "shop",
                                  tls: .prefer).check()
        #expect(note(parsed, contains: "Only the first host"))
    }

    @Test func srvIgnoresThePort() throws {
        let parsed = try Expected("mongodb+srv://ana:pw@c0.mongodb.net:27099/", .mongodb, "c0.mongodb.net:27017", user: "ana", password: "pw",
                                  tls: .verifyFull, usesSRV: true).check()
        #expect(note(parsed, contains: "port"))
    }

    @Test(arguments: [
        Expected("mongodb://mongo.acme.io/?w=majority", .mongodb, "mongo.acme.io:27017", tls: .disable, options: ["w": "majority"]),
        Expected("mongodb://mongo.acme.io?w=majority", .mongodb, "mongo.acme.io:27017", tls: .disable, options: ["w": "majority"]),
        Expected("postgres://db.acme.io:/shop/", .postgres, "db.acme.io:5432", database: "shop", tls: .prefer),
        Expected("postgres://ana:@db.acme.io/shop", .postgres, "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer),
        Expected("postgres://:pw@db.acme.io/shop", .postgres, "db.acme.io:5432", password: "pw", database: "shop", tls: .prefer),
        Expected("postgres://a%40b:p%3Aw%2F%23@db.acme.io/my%20shop", .postgres, "db.acme.io:5432", user: "a@b", password: "p:w/#", database: "my shop", tls: .prefer),
        Expected("mysql://ana:p%C3%A1ss@db.acme.io/shop", .mysql, "db.acme.io:3306", user: "ana", password: "páss", database: "shop", tls: .prefer),
        Expected("mysql://ana:a+b@db.acme.io/shop", .mysql, "db.acme.io:3306", user: "ana", password: "a+b", database: "shop", tls: .prefer),
        Expected("postgres://ana@my_db-1.internal/shop", .postgres, "my_db-1.internal:5432", user: "ana", database: "shop", tls: .prefer),
    ])
    func details(_ expected: Expected) throws { try expected.check() }

    @Test func missingHostBecomesLocalhost() throws {
        for text in ["postgres:///shop", "postgresql://", "redis://", "postgres://ana:pw@/shop", "postgres://:5433/shop"] {
            let parsed = try ConnectionStringParser.parse(text)
            #expect(parsed.config.primaryHost.host == "localhost")
            #expect(note(parsed, contains: "localhost"))
        }
    }

    @Test func addressInParameters() throws {
        try Expected("postgresql:///shop?host=db.acme.io&port=5433&user=ana&password=pw", .postgres, "db.acme.io:5433", user: "ana", password: "pw",
                     database: "shop", tls: .prefer).check()
    }

    @Test(arguments: ["postgresql://ana@%2Fvar%2Frun%2Fpostgresql/shop", "postgresql:///shop?host=/cloudsql/acme:us-east1:main&user=ana"])
    func unixSocketsFallBackToLocalhost(_ text: String) throws {
        let parsed = try Expected(text, .postgres, "localhost:5432", user: "ana", database: "shop", tls: .disable).check()
        #expect(note(parsed, contains: "Unix sockets"))
    }

    // MARK: Redis and Memcached

    @Test func redisCredentials() throws {
        try Expected("redis://:pw@cache.acme.io", .redis, "cache.acme.io:6379", password: "pw", tls: .disable).check()
        try Expected("redis://app:pw@cache.acme.io", .redis, "cache.acme.io:6379", user: "app", password: "pw", tls: .disable).check()
        try Expected("redis://app:@cache.acme.io", .redis, "cache.acme.io:6379", user: "app", tls: .disable).check()
        let parsed = try Expected("redis://hunter2@cache.acme.io", .redis, "cache.acme.io:6379", password: "hunter2", tls: .disable).check()
        #expect(note(parsed, contains: "read as the password"))
    }

    @Test func redisDatabase() throws {
        try Expected("redis://cache.acme.io?db=5", .redis, "cache.acme.io:6379", database: "5", tls: .disable).check()
        try Expected("redis://cache.acme.io/007", .redis, "cache.acme.io:6379", database: "7", tls: .disable).check()
        for text in ["redis://cache.acme.io/shop", "redis://cache.acme.io/-1", "redis://cache.acme.io/99999999999999999999999"] {
            let parsed = try Expected(text, .redis, "cache.acme.io:6379", tls: .disable).check()
            #expect(note(parsed, contains: "Redis databases are numbers"))
        }
    }

    @Test func memcachedHasNoCredentialsNorDatabases() throws {
        let parsed = try Expected("memcached://ana:pw@mc.acme.io/x", .memcached, "mc.acme.io:11211", tls: .disable).check()
        #expect(note(parsed, contains: "authentication is not supported"))
        #expect(note(parsed, contains: "no databases"))
    }

    // MARK: Parameters

    @Test func unknownParametersStayAsWritten() throws {
        try Expected("postgres://ana@db.acme.io/shop?application_name=my%20app&connect_timeout=10&channel_binding=require&Flag", .postgres,
                     "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer,
                     options: ["application_name": "my app", "connect_timeout": "10", "channel_binding": "require", "Flag": ""]).check()
    }

    @Test func repeatedParametersKeepTheLast() throws {
        let parsed = try Expected("mysql://db.acme.io/shop?charset=latin1&charset=utf8mb4", .mysql, "db.acme.io:3306", database: "shop",
                                  tls: .prefer, options: ["charset": "utf8mb4"]).check()
        #expect(note(parsed, contains: "more than once"))
    }

    @Test func parametersOverrideUserinfo() throws {
        try Expected("postgres://ana:one@db.acme.io/shop?user=bob&password=two", .postgres, "db.acme.io:5432", user: "bob", password: "two",
                     database: "shop", tls: .prefer).check()
    }

    // MARK: Errors

    @Test(arguments: ["", "   \n ", "hello", "hello world", "select 1", "db.acme.io", "db.acme.io:8080", "user@db.acme.io", "://", "postgres", "postgres:",
                      "postgres:/db", "https://acme.io/path", "sqlserver://sa:hunter2@db.acme.io", "ftp://a:hunter2@b", "user=ana password=hunter2",
                      "postgres://ana:hunter2@db.acme.io:99999/shop", "postgres://ana:hunter2@db.acme.io:0/shop", "postgres://ana:hunter2@db.acme.io:5x/shop",
                      "postgres://ana:hunter2@-oProxyCommand=x/shop", "postgres://ana:hunter2@[::1/shop",
                      "postgres://ana:hunter2@[zz]/shop", "postgres://ana:hunter2@[::1]x/shop", "postgres://ana:hunter2@a..b!/shop",
                      "postgres://ana:hunter2%00@db.acme.io/shop", "postgres://ana%00x:hunter2@db.acme.io/shop", "postgres://db.acme.io/shop?port=hunter2",
                      "mysql://db.acme.io/shop?a=%00", "host=db.acme.io password='hunter2", "host=db.acme.io password=hunter2 extra words"])
    func rejects(_ text: String) {
        #expect(!ConnectionStringParser.canParse(text))
        let error = #expect(throws: DBError.self) { try ConnectionStringParser.parse(text) }
        #expect(error?.localizedDescription.contains("hunter2") == false)
        #expect(error?.localizedDescription.isEmpty == false)
    }

    @Test func unsupportedSchemesAreNamed() {
        let error = #expect(throws: DBError.self) { try ConnectionStringParser.parse("sqlserver://sa:x@db.acme.io") }
        #expect(error?.localizedDescription.contains("sqlserver") == true)
    }

    @Test func oversizedTextIsRejected() {
        #expect(!ConnectionStringParser.canParse("postgres://" + String(repeating: "a", count: 70_000)))
    }
}
