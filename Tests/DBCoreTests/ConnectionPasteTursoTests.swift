import DBCore
import Foundation
import Testing

@Suite("Pasted connections: Turso and libSQL")
struct ConnectionPasteTursoTests {
    static let token = "eyJhbGciOiJFZERTQSJ9.eyJhIjoicm8ifQ.c2ln"

    @Test(arguments: [
        ("libsql://shop-acme.turso.io?authToken=\(token)", "shop-acme.turso.io:443"),
        ("libsql://shop-acme.aws-us-east-1.turso.io/?auth_token=\(token)", "shop-acme.aws-us-east-1.turso.io:443"),
        ("turso://shop-acme.turso.io?jwt=\(token)", "shop-acme.turso.io:443"),
        ("TURSO_DATABASE_URL=\"libsql://shop-acme.turso.io\"\nTURSO_AUTH_TOKEN=\"\(token)\"", "shop-acme.turso.io:443"),
        ("export TURSO_AUTH_TOKEN=\(token)\nTURSO_API_TOKEN=hunter2\nTURSO_ORG=acme\nexport TURSO_DATABASE_URL=libsql://shop-acme.turso.io", "shop-acme.turso.io:443"),
        ("STORAGE_TURSO_DATABASE_URL=https://shop-acme.turso.io\nSTORAGE_TURSO_AUTH_TOKEN='\(token)'", "shop-acme.turso.io:443"),
        ("DATABASE_URL=libsql://shop-acme.turso.io\nTURSO_AUTH_TOKEN=\(token)", "shop-acme.turso.io:443"),
        ("DATABASE_URL=libsql://shop-acme.turso.io\nDATABASE_AUTH_TOKEN=\(token)", "shop-acme.turso.io:443"),
        ("TURSO_DATABASE_URL=wss://shop-acme.turso.io TURSO_AUTH_TOKEN=\(token) pnpm dev", "shop-acme.turso.io:443"),
        ("libsql://db.example.com:8443?authToken=\(token)", "db.example.com:8443"),
        ("https://db.example.com:8443?authToken=\(token)", "db.example.com:8443"),
        ("curl https://shop-acme.turso.io/v2/pipeline -H 'Authorization: Bearer \(token)' -d '{}'", "shop-acme.turso.io:443"),
        ("turso db shell 'libsql://shop-acme.turso.io?authToken=\(token)'", "shop-acme.turso.io:443"),
        ("const db = createClient({ url: \"libsql://shop-acme.turso.io\", authToken: \"\(token)\" });", "shop-acme.turso.io:443"),
        ("export default {\n  dialect: 'turso',\n  dbCredentials: {\n    url: 'libsql://shop-acme.turso.io',\n    authToken: '\(token)',\n  },\n}", "shop-acme.turso.io:443"),
        ("sqlite+libsql://shop-acme.turso.io?authToken=\(token)&secure=true", "shop-acme.turso.io:443"),
    ])
    func whole(_ text: String, _ host: String) throws {
        let parsed = try ConnectionStringParser.parse(text), config = parsed.config
        #expect(config.service == .libSQL && config.hosts.map(\.description) == [host])
        #expect(config.password == Self.token && config.username == nil && config.database == nil && config.options.isEmpty)
        #expect(config.tls == TLSConfig(mode: .verifyFull) && config.problem == nil && parsed.missing.isEmpty)
        #expect(!parsed.notes.joined().contains(Self.token) && !parsed.notes.joined().contains("hunter2"))
    }

    @Test(arguments: ["https://shop-acme.turso.io", "libsql://shop-acme.turso.io", "https://shop-acme.turso.io/v3/pipeline", "http://shop-acme.turso.io",
                      "sqlite+libsql://shop-acme.turso.io?secure=true", "TURSO_DATABASE_URL=libsql://shop-acme.turso.io\nTURSO_AUTH_TOKEN=<token>"])
    func theTokenIsAskedFor(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts == [HostPort(host: "shop-acme.turso.io", port: 443)] && parsed.config.tls.mode == .verifyFull)
        #expect(parsed.config.password == nil && parsed.missing == [.password])
    }

    @Test func onlyTheTokenAsksForTheHost() throws {
        let parsed = try ConnectionStringParser.parse("TURSO_AUTH_TOKEN=\(Self.token)")
        #expect(parsed.config.service == .libSQL && parsed.config.password == Self.token)
        #expect(parsed.missing == [.host] && parsed.config.problem == .missingHost)
        #expect(try ConnectionStringParser.parse("TURSO_DATABASE_URL=<database-url>\nTURSO_AUTH_TOKEN=\(Self.token)").missing == [.host])
    }

    @Test func theKeyOfTheDatabaseIsKeptApart() throws {
        let config = try ConnectionStringParser.parse("turso://shop-acme.turso.io?auth_token=\(Self.token)&remote_encryption_key=c2VjcmV0").config
        #expect(config.options == ["remote_encryption_key": "c2VjcmV0"])
        #expect(!ConnectionStringFormatter.string(from: config, includePassword: false).contains("c2VjcmV0"))
    }

    // MARK: Without TLS

    @Test func serversOfThisMacNeedNoTLS() throws {
        for text in ["libsql://127.0.0.1:8080?tls=0", "TURSO_DATABASE_URL=http://127.0.0.1:8080", "libsql://127.0.0.1:8080?tls=0&authToken=\(Self.token)"] {
            let parsed = try ConnectionStringParser.parse(text)
            #expect(parsed.config.hosts == [HostPort(host: "127.0.0.1", port: 8080)] && parsed.config.tls.mode == .disable && parsed.config.environment == .local)
            #expect(parsed.missing.isEmpty)
        }
    }

    /// Any page has such an address, so the user has to say what it is.
    @Test func theChoiceOfTheUserTellsWhatAnAddressIs() throws {
        for text in ["http://127.0.0.1:8080", "https://db.example.com"] {
            #expect(!ConnectionStringParser.canParse(text))
            #expect(try ConnectionStringParser.parse(text, as: .turso).config.service == .libSQL)
        }
        #expect(!ConnectionStringParser.canParse("https://docs.turso.tech/x") && !ConnectionStringParser.canParse("https://docs.turso.io"))
    }

    @Test(arguments: [
        "http://db.example.com:8080?authToken=\(token)", "libsql://db.example.com:8080?tls=0&authToken=\(token)", "ws://shop-acme.turso.io?authToken=\(token)",
        "TURSO_DATABASE_URL=http://10.0.0.4:8080\nTURSO_AUTH_TOKEN=\(token)", "http://localhost.evil.com:8080?authToken=\(token)",
        "http://host.docker.internal:8080?authToken=\(token)", "http://127.0.0.1.evil.com?authToken=\(token)",
    ])
    func aTokenNeverGoesInClearText(_ text: String) {
        let message = refusal(text)
        #expect(message.contains("without encryption") && !message.contains(Self.token))
    }

    @Test(arguments: [
        ("libsql://a.turso.io?authToken=one&jwt=two", "more than one token"), ("https://a.turso.io?tls=0&authToken=x", "opposite things"),
        ("http://127.0.0.1:8080?tls=1&authToken=x", "opposite things"), ("libsql://127.0.0.1?tls=0", "needs a port"), ("libsql://db.example.com/tenant/one", "path"),
        ("libsql://ana:hunter2@db.example.com", "user and password"), ("libsql://a.turso.io,b.turso.io", "host"), ("libsql://", "host"),
        ("libsql://a.turso.io?authToken=a%0Ab", "characters"), ("libsql://-evil", "host"),
    ])
    func mistakesAreExplained(_ text: String, _ reason: String) {
        let message = refusal(text)
        #expect(message.contains(reason) && !message.contains("hunter2"), "\(message)")
    }

    @Test func aLocalFileIsAFile() throws {
        #expect(try service("TURSO_DATABASE_URL=file:local.db") == .file(SQLiteFile(path: "local.db")))
    }

    @Test func theNameAndTheEnvironmentComeFromTheHost() throws {
        let config = try ConnectionStringParser.parse("libsql://shop-prod-acme.turso.io?authToken=x").config
        #expect(config.name == "shop-prod-acme" && config.environment == .production)
    }
}
