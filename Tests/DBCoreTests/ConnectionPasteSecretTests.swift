import DBCore
import Foundation
import Testing

/// A text can have several servers. The secret of one never goes to another: what is not clear is asked for.
@Suite("Pasted connections: each secret goes to its server")
struct ConnectionPasteSecretTests {
    private static let token = ConnectionPasteTursoTests.token
    private static let other = "eyJhbGciOiJFZERTQSJ9.hunter2.c2ln"

    // MARK: libSQL

    /// The first database, and a token that is not known to be of it.
    @Test(arguments: [
        "STAGING_LIBSQL_URL=https://staging.example.net\nPROD_LIBSQL_URL=libsql://prod-acme.turso.io\nPROD_LIBSQL_AUTH_TOKEN=\(other)",
        "USERS_TURSO_DATABASE_URL=libsql://staging.example.net\nLOGS_TURSO_DATABASE_URL=libsql://logs-acme.turso.io\nLOGS_TURSO_AUTH_TOKEN=\(other)",
        // One without a name of its own can be of any of them.
        "STAGING_LIBSQL_URL=https://staging.example.net\nPROD_LIBSQL_URL=libsql://prod-acme.turso.io\nLIBSQL_AUTH_TOKEN=\(other)",
        "LIBSQL_URL=https://staging.example.net\nTURSO_AUTH_TOKEN=\(other)\nDATABASE_URL=libsql://prod-acme.turso.io",
        "TURSO_DATABASE_URL=https://staging.example.net\nTURSO_URL=libsql://prod-acme.turso.io\nTURSO_AUTH_TOKEN=\(other)",
        "STAGING_LIBSQL_URL=https://staging.example.net\nPROD_TURSO_AUTH_TOKEN=\(other)",
        "A=libsql://staging.example.net\nB=libsql://prod-acme.turso.io\nTURSO_AUTH_TOKEN=\(other)", "A=libsql://staging.example.net\nPROD_DB_AUTH_TOKEN=\(other)",
        // Of another service.
        "curl https://api.openai.com/v1/models -H \"Authorization: Bearer \(other)\"\nlibsql://staging.example.net",
        "curl https://api.openai.com/v1/models \\\n  -H \"Authorization: Bearer \(other)\"\n\nLIBSQL_URL=https://staging.example.net",
        "curl https://api.openai.com/v1/models -H 'Authorization: Bearer \(other)' && curl libsql://staging.example.net", "curl api.openai.com -H 'Authorization: Bearer \(other)'; turso db shell libsql://staging.example.net", "curl api.openai.com -H 'Authorization: Bearer \(other)'&&turso db shell libsql://staging.example.net",
        "libsql://staging.example.net\n\ncurl https://prod-acme.turso.io/v2/pipeline \\\n  -H 'Authorization: Bearer \(other)'",
        "const a = createClient({ url: \"libsql://staging.example.net\" }), b = createClient({ url: \"libsql://prod-acme.turso.io\", authToken: \"\(other)\" });",
        "const db = createClient({ url: 'libsql://staging.example.net' });\n// https://www.twilio.com/console\nconst authToken = '\(other)';",
        // With the same names.
        "TURSO_DATABASE_URL=libsql://prod-acme.turso.io\nTURSO_AUTH_TOKEN=\(other)\nTURSO_DATABASE_URL=https://staging.example.net",
        // Each command has its own variables.
        "LIBSQL_URL=https://staging.example.net PORT=1 pnpm dev\nLIBSQL_URL=libsql://prod-acme.turso.io LIBSQL_AUTH_TOKEN=\(other) pnpm dev",
        "LIBSQL_URL=https://staging.example.net\nLIBSQL_URL=libsql://prod-acme.turso.io LIBSQL_AUTH_TOKEN=\(other) pnpm dev",
    ])
    func theTokenOfAnotherServerIsNotUsed(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts == [HostPort(host: "staging.example.net", port: 443)] && parsed.config.service == .libSQL)
        #expect(parsed.config.password == nil && parsed.missing == [.password])
        #expect(note(parsed, contains: "does not say that it is for this database") && !parsed.notes.joined().contains("hunter2"))
    }

    @Test(arguments: [
        "USERS_TURSO_DATABASE_URL=libsql://users-acme.turso.io\nLOGS_TURSO_AUTH_TOKEN=\(other)\nLOGS_TURSO_DATABASE_URL=libsql://logs-acme.turso.io\nUSERS_TURSO_AUTH_TOKEN=\(token)",
        // The ones of a group open all its databases, and Turso is one server.
        "USERS_TURSO_DATABASE_URL=libsql://users-acme.turso.io\nLOGS_TURSO_DATABASE_URL=libsql://logs-acme.turso.io\nTURSO_AUTH_TOKEN=\(token)",
        "USERS_LIBSQL_URL=libsql://users-acme.turso.io\nUSERS_TURSO_AUTH_TOKEN=\(token)\nLOGS_LIBSQL_URL=https://logs.example.net\nLOGS_LIBSQL_AUTH_TOKEN=\(other)",
        "ASTRO_DB_REMOTE_URL=libsql://users-acme.turso.io\nASTRO_DB_APP_TOKEN=\(token)\nTURSO_AUTH_TOKEN=\(other)",
        "curl https://api.openai.com/v1 -H 'Authorization: Bearer \(other)'\ncurl https://users-acme.turso.io/v2/pipeline \\\n  -X POST \\\n  -H 'Authorization: Bearer \(token)' \\\n  -d '{}'",
        "a({ url: 'libsql://users-acme.turso.io', authToken: '\(token)' }); b({ url: 'libsql://logs-acme.turso.io', authToken: '\(other)' })",
        "// https://docs.turso.tech\nexport default {\n  dbCredentials: {\n    url: 'libsql://users-acme.turso.io',\n    authToken: '\(token)',\n  },\n}",
        "url = 'libsql://users-acme.turso.io'\nauth_token = '\(token)'", "libsql.connect('local.db', sync_url='libsql://users-acme.turso.io', auth_token='\(token)')",
        "TURSO_DATABASE_URL=libsql://users-acme.turso.io TURSO_AUTH_TOKEN=\(token) pnpm dev\nTURSO_DATABASE_URL=libsql://logs-acme.turso.io TURSO_AUTH_TOKEN=\(other) pnpm dev",
    ])
    func eachDatabaseGetsItsOwn(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts == [HostPort(host: "users-acme.turso.io", port: 443)] && parsed.config.password == Self.token && parsed.missing.isEmpty)
    }

    @Test func severalDatabasesInVariablesAreReported() throws {
        let parsed = try ConnectionStringParser.parse("A_TURSO_URL=libsql://a-acme.turso.io\nA_TURSO_AUTH_TOKEN=\(Self.token)\nB_TURSO_URL=libsql://b-acme.turso.io\nB_TURSO_AUTH_TOKEN=\(Self.other)")
        #expect(note(parsed, contains: "more than one connection string") && parsed.config.password == Self.token)
        #expect(!note(try ConnectionStringParser.parse("TURSO_URL=libsql://a-acme.turso.io\nTURSO_AUTH_TOKEN=\(Self.token)"), contains: "more than one"))
        // Without any address, nobody knows of which one they are.
        let tokens = try ConnectionStringParser.parse("A_TURSO_AUTH_TOKEN=\(Self.token)\nB_TURSO_AUTH_TOKEN=\(Self.other)")
        #expect(tokens.missing == [.host, .password] && tokens.config.password == nil)
    }

    /// Cloudflare gets no token of others either.
    @Test func theTokenOfAPageOfD1ComesFromItsCommand() throws {
        let page = "https://api.cloudflare.com/client/v4/accounts/\(String(repeating: "a", count: 32))/d1/database/11111111-2222-3333-4444-555555555555/query"
        let mixed = try ConnectionStringParser.parse("curl https://api.openai.com/v1 -H 'Authorization: Bearer \(Self.other)'\ncurl \(page)")
        #expect(mixed.config.password == nil && mixed.missing == [.password])
        #expect(try ConnectionStringParser.parse("curl https://api.openai.com/v1 -H 'Authorization: Bearer \(Self.other)'\ncurl \(page) \\\n -H 'Authorization: Bearer abc123'").config.password == "abc123")
    }

    // MARK: Commands

    @Test(arguments: [
        "psql -h staging.example.com -U app shop\nPGUSER=app PGPASSWORD=hunter2 psql -h prod.example.com shop", "psql -h staging.example.com -U app shop\nPGPASSWORD=hunter2 psql -h prod.example.com -U app shop",
        "psql -h staging.example.com -U app shop\nexport PGPASSWORD=hunter2\npsql -h prod.example.com -U app shop", "$ psql -h staging.example.com -U app shop\n$ PGPASSWORD=hunter2 psql -h prod.example.com",
        "psql postgres://app@staging.example.com/shop\nPGPASSWORD=hunter2 psql postgres://app@prod.example.com/shop", "psql -h staging.example.com -U app shop\nPGPASSWORD=hunter2 \\\n  psql -h prod.example.com",
        "PGPASSWORD=hunter2 PGHOST=prod.example.com pnpm dev\npsql -h staging.example.com -U app shop", "psql -h staging.example.com -U app shop && PGPASSWORD=hunter2 psql -h prod.example.com",
        "mysql -h staging.example.com -u app shop\nMYSQL_PWD=hunter2 mysql -h prod.example.com -u app shop", "mysqldump -h staging.example.com -u app shop | MYSQL_PWD=hunter2 mysql -h prod.example.com",
        "redis-cli -h staging.example.com\nREDISCLI_AUTH=hunter2 redis-cli -h prod.example.com",
    ])
    func thePasswordOfAnotherCommandIsNotUsed(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts.map(\.host) == ["staging.example.com"] && parsed.config.password == nil && parsed.missing == [.password])
        #expect(note(parsed, contains: "but not for this command") && !parsed.notes.joined().contains("hunter2"))
    }

    @Test(arguments: [
        "export PGPASSWORD=pw\npsql -h staging.example.com -U app shop\nPGPASSWORD=hunter2 psql -h prod.example.com", "PGPASSWORD=pw\n\npsql -h staging.example.com -U app shop",
        "PGPASSWORD=pw psql -h staging.example.com\nPGPASSWORD=hunter2 psql -h prod.example.com", "PGPASSWORD=pw \\\n  psql -h staging.example.com",
        "export PGPASSWORD=hunter2\nPGPASSWORD=pw psql -h staging.example.com",
    ])
    func whatIsSetBeforeACommandIsOfIt(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts.map(\.host) == ["staging.example.com"] && parsed.config.password == "pw" && parsed.missing.isEmpty)
    }

    /// The address of the second command would get the password of the first.
    @Test func onlyTheFirstCommandOfALineIsRead() throws {
        #expect(try ConnectionStringParser.parse("psql \"host=db.acme.io dbname=shop\"; psql -h prod.example.com").config.database == "shop")
        let config = try ConnectionStringParser.parse("PGPASSWORD=pw psql -h staging.example.com -U app && psql postgres://app@prod.example.com/shop").config
        #expect(config.hosts.map(\.host) == ["staging.example.com"] && config.password == "pw")
    }

    // MARK: Variables

    @Test(arguments: [
        "DB_HOST=staging.example.com DB_PORT=5432 pnpm dev\nDB_HOST=prod.example.com DB_PORT=5432 DB_PASSWORD=hunter2 pnpm dev",
        "PGHOST=staging.example.com PGUSER=app psql\nPGHOST=prod.example.com PGPASSWORD=hunter2 psql", "DB_HOST=staging.example.com\nDB_USER=app\nDB_HOST=prod.example.com DB_PASSWORD=hunter2 pnpm dev",
    ])
    func variablesOfTwoCommandsAreNotJoined(_ text: String) throws {
        let config = try ConnectionStringParser.parse(text).config
        #expect(config.hosts.map(\.host) == ["staging.example.com"] && config.password == nil)
    }

    /// The variables of several servers, one under the other. The last ones win, as in a shell, and the first password is not of them.
    @Test(arguments: [
        "# Production\nDB_HOST=prod.example.com\nDB_PASSWORD=hunter2\nDB_PORT=5432\n\n# Staging\nDB_HOST=staging.example.com\nDB_USER=app", "PGPASSWORD=hunter2\nPGHOST=prod.example.com\nPGUSER=app\nPGHOST=staging.example.com",
        "host: prod.example.com\nport: 5432\nuser: app\npassword: hunter2\n\nhost: staging.example.com\nport: 5432\nuser: app",
        "export PGHOST=prod.example.com\nexport PGPASSWORD=hunter2\npsql -h staging.example.com -U app", "export PGHOST=prod.example.com PGPASSWORD=hunter2\nexport PGHOST=staging.example.com\npsql -U app shop",
    ])
    func thePasswordOfAnEarlierServerIsNotUsed(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts.map(\.host) == ["staging.example.com"] && parsed.config.password == nil && parsed.missing == [.password])
        #expect(note(parsed, contains: "so it was not used") && !parsed.notes.joined().contains("hunter2"))
    }

    @Test(arguments: [
        "DB_HOST=prod.example.com\nDB_PASSWORD=hunter2\nDB_PORT=5432\nDB_HOST=staging.example.com\nDB_PASSWORD=pw", "DB_PASSWORD=hunter2\nDB_HOST=prod.example.com\nDB_PORT=5432\nDB_PASSWORD=pw\nDB_HOST=staging.example.com",
        "DB_HOST=prod.example.com\nDB_HOST=staging.example.com\nDB_PASSWORD=pw\nDB_PORT=5432", "DB_HOST=staging.example.com\nDB_PASSWORD=pw\nDB_PORT=5432\nDB_HOST=staging.example.com",
        "export PGHOST=staging.example.com PGPASSWORD=pw\npsql -U app shop",
    ])
    func theLastOnesAreOfTheLastServer(_ text: String) throws {
        let config = try ConnectionStringParser.parse(text).config
        #expect(config.hosts.map(\.host) == ["staging.example.com"] && config.password == "pw")
    }

    @Test func variablesOfOneCommandAreRead() throws {
        for text in ["PGHOST=db.acme.io PGUSER=ana PGPASSWORD=pw psql", "NODE_ENV=production\nDB_HOST=db.acme.io DB_USER=ana DB_PASSWORD=\"pw\" DB_PORT=5432 pnpm dev", "PGHOST=\"db.acme.io\" PGUSER=ana PGPASSWORD=pw pnpm dev\nNote: only for tests"] {
            let config = try ConnectionStringParser.parse(text).config
            #expect(config.hosts.map(\.host) == ["db.acme.io"] && config.username == "ana" && config.password == "pw", "\(text)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func longTextsAreReadOnce() {
        for piece in ["://a.turso.io ", "libsql://", "{", "authorization: bearer x ; ", "A=1 b && ", "A=\"1\" ", "TURSO_URL=https://a\n", "psql ", "'\"`", "$("] {
            let text = String(String(repeating: piece, count: 64 * 1024 / piece.utf8.count).prefix(60_000))
            for start in ["", "authorization: bearer x https://a.b ", "authToken: 'x' libsql://a.b "] { _ = ConnectionStringParser.canParse(start + text) }
        }
    }
}
