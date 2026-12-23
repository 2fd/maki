import DBCore
import Foundation
import Testing

/// Servers in several variables or settings, and what the user still has to fill in (SVC-3).
@Suite("Pasted connections: variables and placeholders")
struct ConnectionPasteVariablesTests {
    @Test(arguments: [
        Expected("PGHOST=db.acme.io\nPGPORT=5433\nPGUSER=ana\nPGPASSWORD=hunter2\nPGDATABASE=shop\nPGSSLMODE=verify-full\nPGCHANNELBINDING=require", .postgres, "db.acme.io:5433", user: "ana",
                 password: "hunter2", database: "shop", tls: .verifyFull, options: ["channel_binding": "require"]),
        Expected("export PGDATABASE='shop'\nexport PGPASSWORD=\"hun ter2\"\n# export PGHOST=old.acme.io\nexport PGUSER='ana'\nexport PGHOST='db.acme.io';", .postgres, "db.acme.io:5432",
                 user: "ana", password: "hun ter2", database: "shop", tls: .prefer),
        Expected("POSTGRES_USER=ana\nPOSTGRES_PASSWORD=hunter2 # the real one\nPOSTGRES_DB=shop\nPOSTGRES_HOST=localhost\nNODE_ENV=test", .postgres, "localhost:5432", user: "ana",
                 password: "hunter2", database: "shop", tls: .disable),
        Expected("DB_CONNECTION=mysql\nDB_HOST=db.acme.io\nDB_PORT=3307\nDB_DATABASE=shop\nDB_USERNAME=ana\nDB_PASSWORD=\"hunter2\"", .mysql, "db.acme.io:3307", user: "ana",
                 password: "hunter2", database: "shop", tls: .prefer),
        Expected("DATABASE_HOST=aws.connect.psdb.cloud\nDATABASE_USERNAME=ana\nDATABASE_PASSWORD=hunter2\nDATABASE_NAME=shop", .mysql, "aws.connect.psdb.cloud:3306", user: "ana",
                 password: "hunter2", database: "shop", tls: .prefer),
        Expected("DB_HOST=aws.connect.psdb.cloud\nDB_CONNECTION=mysql\nDB_USERNAME=ana\nDB_PASSWORD=hunter2\nMYSQL_ATTR_SSL_CA=/etc/ssl/cert.pem", .mysql, "aws.connect.psdb.cloud:3306", user: "ana",
                 password: "hunter2", tls: .verifyFull),
        Expected("MYSQL_HOST: db.acme.io\nMYSQL_USER: ana\nMYSQL_PASSWORD: hunter2\nMYSQL_DATABASE: shop", .mysql, "db.acme.io:3306", user: "ana", password: "hunter2", database: "shop", tls: .prefer),
        Expected("REDIS_HOST=cache.acme.io\nREDIS_PORT=6380\nREDIS_PASSWORD=hunter2\nREDIS_TLS=true", .redis, "cache.acme.io:6380", password: "hunter2", tls: .verifyFull),
        Expected("SMTP_HOST=mail.acme.io\nSMTP_PASSWORD=x\nDB_PASSWORD=hunter2\nDB_USER=ana\nDB_HOST=db.acme.io\nDB_PORT=5432", .postgres, "db.acme.io:5432", user: "ana", password: "hunter2", tls: .prefer),
        // Supabase and DigitalOcean list them one under the other.
        Expected("host: db.abcdefghij.supabase.co\nport: 5432\ndatabase: postgres\nuser: postgres", .postgres, "db.abcdefghij.supabase.co:5432", user: "postgres", database: "postgres", tls: .prefer),
        Expected("username = doadmin\npassword = hunter2\nhost = db-nyc1.b.db.ondigitalocean.com\nport = 25060\ndatabase = defaultdb\nsslmode = REQUIRED", .postgres,
                 "db-nyc1.b.db.ondigitalocean.com:25060", user: "doadmin", password: "hunter2", database: "defaultdb", tls: .require),
        Expected("host=db.acme.io\nport=25060\nusername=ana\npassword=hunter2\ndatabase=shop\nsslmode=require", .postgres, "db.acme.io:25060", user: "ana", password: "hunter2", database: "shop", tls: .require),
    ])
    func blocks(_ expected: Expected) throws {
        let parsed = try expected.check()
        #expect(parsed.missing.isEmpty && !parsed.notes.joined().contains("hunter2"))
    }

    /// The password of one server never goes to another.
    @Test func onlyVariablesOfTheSameServerAreJoined() throws {
        let config = try ConnectionStringParser.parse("STAGING_DB_HOST=db.staging.acme.io\nSTAGING_DB_USER=ana\nSTAGING_DB_PORT=5432\nPROD_DB_PASSWORD=hunter2").config
        #expect(config.primaryHost?.host == "db.staging.acme.io" && config.username == "ana" && config.password == nil)
    }

    @Test func aWholeAddressWinsOverItsParts() throws {
        let config = try ConnectionStringParser.parse("POSTGRES_HOST=other.acme.io\nPOSTGRES_USER=bob\nPOSTGRES_URL=\"postgres://ana:pw@db.acme.io/shop\"").config
        #expect(config.primaryHost?.host == "db.acme.io" && config.username == "ana")
    }

    @Test(arguments: ["SMTP_HOST=mail.acme.io\nSMTP_PORT=25\nSMTP_PASSWORD=x", "DB_HOST=db.acme.io", "host: a\nname: b", "PGUSER=ana\nPGPASSWORD=x", "title: x\nhost: https://acme.io\nport: 1\nuser: a"])
    func otherVariablesAreNotAConnection(_ text: String) { #expect(!ConnectionStringParser.canParse(text)) }

    // MARK: Placeholders

    @Test(arguments: [
        ("postgresql://postgres:[YOUR-DATABASE-PASSWORD]@db.abcdefghijklmnopqrst.supabase.co:5432/postgres", [.password]),
        ("postgresql://postgres.abcdefghijklmnopqrst:[YOUR-DATABASE-PASSWORD]@aws-0-us-east-1.pooler.supabase.com:5432/postgres", [.password]),
        ("postgresql://postgres:[YOUR PASSWORD]@db.abcdefghijklmnopqrst.supabase.co:5432/postgres", [.password]),
        ("postgresql://postgres:[YOUR-PASSWORD]@db.[PROJECT-REF].supabase.co:5432/postgres", [.password, .host]),
        ("postgresql://postgres.[YOUR-TENANT-ID]:pw@db.acme.io/postgres", [.username]),
        ("postgres://<user>:<password>@<host>:<port>/<database>", [.username, .password, .host, .database]),
        ("postgresql://ana:${DB_PASSWORD}@db.acme.io/shop", [.password]), ("postgresql://ana:$DB_PASSWORD@db.acme.io/shop", [.password]),
        ("postgresql://ana:****************@ep-x.us-east-2.aws.neon.tech/shop", [.password]), ("postgresql://ana:{{password}}@db.acme.io/shop", [.password]),
        ("jdbc:postgresql://db.acme.io/shop?user=ana&password={your_password}", [.password]), ("host=db.acme.io user=<username> password=<password>", [.username, .password]),
        ("PGHOST=<your-host>\nPGUSER=ana\nPGPASSWORD=<your-password>", [.host, .password]), ("mysql://ana:<any words>@db.acme.io/shop", [.password]),
        ("redis://default:<password>@cache.acme.io", [.password]),
    ] as [(String, Set<MissingField>)])
    func placeholdersAreMissingFields(_ text: String, _ missing: Set<MissingField>) throws {
        let parsed = try ConnectionStringParser.parse(text), config = parsed.config
        #expect(parsed.missing == missing)
        #expect((config.password == nil) || !missing.contains(.password))
        #expect((config.username == nil) == missing.contains(.username) || text.contains("cache"))
        #expect(config.hosts.isEmpty == missing.contains(.host) && (config.problem == .missingHost) == missing.contains(.host))
        #expect(note(parsed, contains: "placeholder"))
    }

    /// With escapes, or without words that a panel would write, it is what somebody chose.
    @Test(arguments: [
        ("postgres://ana:%3Cpassword%3E@db.acme.io/shop", "<password>"), ("postgres://ana:%24DB_PASSWORD@db.acme.io/shop", "$DB_PASSWORD"), ("postgres://ana:[x]@db.acme.io/shop", "[x]"),
        ("postgres://ana:$ecret@db.acme.io/shop", "$ecret"), ("host=db.acme.io user=ana password=<k3y!>", "<k3y!>"), ("postgres://ana:**@db.acme.io/shop", "**"),
        ("psql -h db.acme.io -U ana", nil),
    ] as [(String, String?)])
    func realPasswordsStay(_ text: String, _ password: String?) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.password == password && parsed.missing.isEmpty)
    }
}
