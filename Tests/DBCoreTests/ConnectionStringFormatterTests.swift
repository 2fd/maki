import DBCore
import Foundation
import Testing

@Suite("Connection string formatter")
struct ConnectionStringFormatterTests {
    private func format(_ text: String, includePassword: Bool = true) throws -> String {
        ConnectionStringFormatter.string(from: try ConnectionStringParser.parse(text).config, includePassword: includePassword)
    }

    @Test(arguments: [
        ("host=db.acme.io user=ana password='p@s/s' dbname='my shop'", "postgresql://ana:p%40s%2Fs@db.acme.io:5432/my%20shop"),
        ("jdbc:mysql://db.acme.io/shop?user=ana&useSSL=true", "mysql://ana@db.acme.io:3306/shop?ssl-mode=REQUIRED"),
        ("mariadb://root@localhost/shop?ssl-mode=preferred", "mysql://root@localhost:3306/shop?ssl-mode=PREFERRED"),
        ("valkeys://:tok@cache.acme.io", "rediss://:tok@cache.acme.io:6379"),
        ("redis://app:@cache.acme.io/2", "redis://app:@cache.acme.io:6379/2"),
        ("localhost:11211", "memcached://localhost:11211"),
        ("mongodb+srv://ana:pw@c0.mongodb.net/shop?w=1&appName=x", "mongodb+srv://ana:pw@c0.mongodb.net/shop?appName=x&w=1"),
        ("mongodb://a.acme.io,b.acme.io?replicaSet=rs0", "mongodb://a.acme.io:27017,b.acme.io:27017/?replicaSet=rs0"),
        ("postgres://ana@[::1]/shop", "postgresql://ana@[::1]:5432/shop"),
        ("redis://[fe80::1%25en0]", "redis://[fe80::1%25en0]:6379"),
        ("postgres://db.acme.io/x?sslmode=verify-ca&sslrootcert=/etc/ca.pem", "postgresql://db.acme.io:5432/x?sslmode=verify-ca&sslrootcert=/etc/ca.pem"),
    ])
    func canonicalForm(_ text: String, _ expected: String) throws {
        #expect(try format(text) == expected)
    }

    @Test func secretsAreLeftOut() throws {
        #expect(try format("postgres://ana:hunter2@db.acme.io/shop", includePassword: false) == "postgresql://ana@db.acme.io:5432/shop")
        #expect(try format("redis://:hunter2@cache.acme.io", includePassword: false) == "redis://cache.acme.io:6379")
        #expect(try format("redis://app:hunter2@cache.acme.io", includePassword: false) == "redis://app:@cache.acme.io:6379")
        #expect(try format("postgres://db.acme.io/shop?sslpassword=hunter2&connect_timeout=5", includePassword: false)
            == "postgresql://db.acme.io:5432/shop?connect_timeout=5")
        #expect(try !format("mongodb://a.acme.io/?authMechanismProperties=AWS_SESSION_TOKEN:hunter2", includePassword: false).contains("hunter2"))
        #expect(try format("mongodb://a.acme.io/?tlsCertificateKeyFilePassword=hunter2").contains("hunter2"))
    }

    @Test func roundTrip() throws {
        var generator = SplitMix(seed: 11)
        let texts = ["ana", "a@b", "p:w", "100%", "%41", "#?/&=+ ", "ñandú 🛒", "\"'`\\", "[x]", "<password>", "a,b;c", "\u{301}x", "$VAR", "tls", "é"]
        let hosts = ["db.acme.io", "localhost", "10.0.0.1", "::1", "2001:db8::1", "my_db-1", "fe80::1%en0"]
        for engine in Engine.allCases where engine.hasServers {
            for mode in TLSMode.allCases {
                for _ in 0..<60 {
                    func maybe(_ values: [String]) -> String? { Bool.random(using: &generator) ? values.randomElement(using: &generator) : nil }
                    let usesSRV = engine == .mongodb && Bool.random(using: &generator)
                    let hostCount = engine == .mongodb && !usesSRV ? Int.random(in: 1...3, using: &generator) : 1
                    let addresses = (0..<hostCount).map { _ in
                        HostPort(host: hosts.randomElement(using: &generator) ?? "db", port: usesSRV ? 27017 : Int.random(in: 1...65535, using: &generator))
                    }
                    var options: [String: String] = [:]
                    for _ in 0..<Int.random(in: 0...3, using: &generator) { options["x" + (maybe(texts) ?? "")] = maybe(texts) ?? "" }
                    let hasCredentials = engine != .memcached
                    let config = ConnectionConfig(
                        name: "x", engine: engine, hosts: addresses, usesSRV: usesSRV, username: hasCredentials ? maybe(texts) : nil,
                        password: hasCredentials ? maybe(texts) : nil,
                        database: engine == .memcached ? nil : engine == .redis ? maybe(["0", "15"]) : maybe(texts),
                        tls: TLSConfig(mode: mode, caCertificatePath: maybe(["/etc/ca.pem", "/my certs/ca@2.pem"])), options: options)
                    let text = ConnectionStringFormatter.string(from: config, includePassword: true)
                    let parsed = try ConnectionStringParser.parse(text)
                    #expect(parsed.config.engine == config.engine)
                    #expect(parsed.config.hosts == config.hosts)
                    #expect(parsed.config.usesSRV == config.usesSRV)
                    #expect(parsed.config.username == config.username)
                    #expect(parsed.config.password == config.password)
                    #expect(parsed.config.database == config.database)
                    var tls = config.tls
                    // libpq would check the certificate if the string named the CA.
                    if engine == .postgres, mode == .require { tls.caCertificatePath = nil }
                    #expect(parsed.config.tls == tls, "\(text)")
                    #expect(parsed.config.options == config.options)
                    #expect(!note(parsed, contains: "Check"), "canonical text is never ambiguous: \(parsed.notes)")
                    #expect(ConnectionStringFormatter.string(from: parsed.config, includePassword: true) == text)
                }
            }
        }
    }
}

@Suite("Connection config")
struct ConnectionConfigTests {
    @Test func descriptionsNeverShowThePassword() throws {
        let parsed = try ConnectionStringParser.parse("postgres://ana:hunter2@db.acme.io/shop?sslpassword=hunter2")
        var dumped = ""
        dump(parsed, to: &dumped)
        dump(parsed.config, to: &dumped)
        for text in ["\(parsed)", "\(parsed.config)", String(reflecting: parsed), String(reflecting: parsed.config), dumped] {
            #expect(!text.contains("hunter2"))
        }
    }
}
