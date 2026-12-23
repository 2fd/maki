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

    // MARK: TLS

    /// What the block asks for its safety is applied.
    @Test(arguments: [
        ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_PASSWORD=hunter2\nREDIS_SCHEME=tls", .verifyFull, nil), ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_TLS=false\nREDIS_SCHEME=rediss", .verifyFull, nil),
        ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_SSL_CERT_REQS=required", .verifyFull, nil), ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_SSL_CERT_REQS=none", .require, nil),
        ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_TLS_ENABLED=true", .verifyFull, nil), ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_USE_SSL=true", .verifyFull, nil),
        ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_TLS_CA_FILE=/a/ca.pem", .verifyFull, "/a/ca.pem"), ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_SSL=false\nREDIS_SSL_CIPHERS=x", .disable, nil),
        ("MYSQL_HOST=db.acme.io\nMYSQL_USER=ana\nMYSQL_SSL_CA=/etc/ssl/cert.pem\nMYSQL_SSL_VERIFY_IDENTITY=true", .verifyFull, nil), ("MYSQL_HOST=db.acme.io\nMYSQL_USER=ana\nMYSQL_SSL_CA=/a/ca.pem", .verifyCA, "/a/ca.pem"),
        ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_PORT=3306\nDB_SSL_CA=/etc/ssl/cert.pem", .verifyFull, nil), ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_PORT=5432\nDB_CA_CERT=/a/ca.pem", .verifyCA, "/a/ca.pem"),
        ("POSTGRES_HOST=db.acme.io\nPOSTGRES_USER=ana\nPOSTGRES_SSL_REJECT_UNAUTHORIZED=true\nPOSTGRES_SSL_ROOT_CERT=/a/ca.pem", .verifyFull, "/a/ca.pem"),
        ("DB_CONNECTION=mysql\nDB_HOST=db.acme.io\nDB_USERNAME=ana\nMYSQL_ATTR_SSL_VERIFY_SERVER_CERT=true", .verifyFull, nil), ("DB_CONNECTION=mysql\nDB_HOST=db.acme.io\nDB_USERNAME=ana\nDB_SSLMODE=require\nMYSQL_ATTR_SSL_CA=/a/ca.pem", .verifyFull, "/a/ca.pem"),
        ("DB_CONNECTION=pgsql\nDB_HOST=db.acme.io\nDB_USERNAME=ana\nPGSSLMODE=verify-full", .verifyFull, nil), ("PGHOST=db.acme.io\nPGUSER=ana\nPGREQUIRESSL=1", .require, nil), ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_SSL_REQUIRED=true", .require, nil),
        ("host: db.acme.io\nport: 5432\nuser: ana\nssl_ca: /a/ca.pem\nsslmode: require", .verifyCA, "/a/ca.pem"),
        // Next to an address.
        ("REDIS_URL=redis://:hunter2@db.acme.io:6379\nREDIS_TLS=true", .verifyFull, nil), ("DATABASE_URL=\"mysql://ana:pw@db.acme.io/shop\"\nDATABASE_SSL_CA=/a/ca.pem\nDATABASE_SSL_VERIFY_IDENTITY=true", .verifyFull, "/a/ca.pem"),
        ("DATABASE_URL=postgres://ana:pw@db.acme.io/shop\nPGSSLMODE=verify-full", .verifyFull, nil), ("DATABASE_URL=postgres://ana:pw@db.acme.io/shop?sslmode=require\nPGSSLMODE=verify-full", .require, nil),
        // Of something else.
        ("DB_HOST=db.acme.io\nDB_USER=ana\nSMTP_TLS=true\nREDIS_TLS_VERIFY=true\nNODE_TLS_REJECT_UNAUTHORIZED=1", .prefer, nil), ("host: db.acme.io\nport: 5432\nuser: ana\nSMTP_TLS_VERIFY: true", .prefer, nil),
        ("REDIS_URL=redis://db.acme.io:6379\nREDIS_TLS_URL=rediss://:hunter2@other.acme.io:6380", .disable, nil),
    ] as [(String, TLSMode, String?)])
    func whatABlockSaysAboutTLS(_ text: String, _ mode: TLSMode, _ authority: String?) throws {
        let parsed = try ConnectionStringParser.parse(text), config = parsed.config
        #expect(config.primaryHost?.host == "db.acme.io" && config.tls == TLSConfig(mode: mode, caCertificatePath: authority))
        #expect(config.parameterProblems.isEmpty && !config.options.values.joined().contains("hunter2"))
    }

    /// What nobody applies stops the connection.
    @Test(arguments: [
        ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_SSLMODE=require\nDB_SSL_VERIFY=true", "ssl_verify"), ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_VERIFY_SERVER_CERT=true", "verify_server_cert"),
        ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_SSL_CA_BUNDLE=/a", "ssl_ca_bundle"), ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_CA_DATA=TUlJ", "ssl_ca_data"), ("DB_HOST=db.acme.io\nDB_USER=ana\nDB_SSL_CRL=/a.crl", "ssl_crl"),
        ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_SSL=false\nREDIS_SSL_CERT_REQS=required", "ssl_cert_reqs"), ("REDIS_HOST=db.acme.io\nREDIS_PORT=6379\nREDIS_TLS_CERT=/a.pem\nREDIS_TLS_KEY=/a.key", "tls_cert"),
    ])
    func whatIsNotAppliedStopsTheConnection(_ text: String, _ parameter: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.parameterProblems.map(\.parameter) == [parameter] && parsed.notes.contains(parsed.config.parameterProblems[0].message))
    }

    /// A key does not go to the parameters, which everybody can see.
    @Test(arguments: ["\"-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\"", "LS0tLS1CRUdJTiBQUklWQVRFIEtFWS0tLS0t"])
    func theContentsOfACertificateAreNotAPath(_ contents: String) throws {
        let parsed = try ConnectionStringParser.parse("DB_HOST=db.acme.io\nDB_USER=ana\nDB_SSL_CA=\(contents)\nDB_SSL_KEY=\(contents)\nDB_SSL_KEY_PASSWORD=hunter2")
        #expect(parsed.missing == [.caCertificate, .clientCertificate] && note(parsed, contains: "Save it in a file"))
        #expect(parsed.config.tls.mode == .verifyCA && parsed.config.options == ["ssl_key": "certificate.pem"])
        #expect(!"\(parsed)".contains("MIIB") && !parsed.notes.joined().contains("LS0t"))
    }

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
