import DBCore
import Foundation
import Testing

@Suite("Connection strings: TLS")
struct ConnectionStringTLSTests {
    @Test(arguments: [
        // libpq and pgjdbc
        ("postgres://db.acme.io/x?sslmode=disable", .disable), ("postgres://db.acme.io/x?sslmode=allow", .prefer),
        ("postgres://db.acme.io/x?sslmode=prefer", .prefer), ("postgres://db.acme.io/x?sslmode=require", .require),
        ("postgres://db.acme.io/x?sslmode=verify-ca", .verifyCA), ("postgres://db.acme.io/x?sslmode=verify-full", .verifyFull),
        ("postgres://db.acme.io/x?sslmode=no-verify", .require), ("postgres://db.acme.io/x?requiressl=1", .require),
        ("postgres://db.acme.io/x?requiressl=0", .prefer), ("postgres://db.acme.io/x?ssl=true", .verifyFull),
        ("postgres://db.acme.io/x?ssl", .verifyFull), ("postgres://db.acme.io/x?ssl=false", .disable),
        ("postgres://db.acme.io/x?ssl=true&sslmode=require", .require), ("postgres://localhost/x?sslmode=require", .require),
        // MySQL family
        ("mysql://db.acme.io/x?ssl-mode=DISABLED", .disable), ("mysql://db.acme.io/x?ssl-mode=PREFERRED", .prefer),
        ("mysql://db.acme.io/x?ssl-mode=REQUIRED", .require), ("mysql://db.acme.io/x?ssl-mode=VERIFY_CA", .verifyCA),
        ("mysql://db.acme.io/x?ssl-mode=VERIFY_IDENTITY", .verifyFull), ("jdbc:mysql://db.acme.io/x?sslMode=VERIFY_IDENTITY", .verifyFull),
        ("jdbc:mariadb://db.acme.io/x?sslMode=trust", .require), ("mysql://db.acme.io/x?ssl_mode=required", .require),
        ("jdbc:mysql://db.acme.io/x?useSSL=false", .disable), ("jdbc:mysql://db.acme.io/x?useSSL=true", .require),
        ("jdbc:mysql://db.acme.io/x?useSSL=true&requireSSL=true&verifyServerCertificate=true", .verifyFull),
        ("jdbc:mysql://db.acme.io/x?useSSL=true&verifyServerCertificate=false", .require),
        ("jdbc:mariadb://db.acme.io/x?useSSL=true&trustServerCertificate=true", .require),
        ("mysql://db.acme.io/x?sslaccept=strict", .verifyFull), ("mysql://db.acme.io/x?sslaccept=accept_invalid_certs", .require),
        ("mysql://db.acme.io/x?tls=true", .verifyFull), ("mysql://db.acme.io/x?tls=skip-verify", .require),
        ("mysql://db.acme.io/x?ssl={\"rejectUnauthorized\":true}", .verifyFull),
        ("mysql://db.acme.io/x?ssl=%7B%22rejectUnauthorized%22%3A%20false%7D", .require),
        ("mysql://db.acme.io/x?ssl-ca=/etc/ca.pem", .verifyCA),
        // Redis
        ("redis://cache.acme.io?ssl=true", .verifyFull), ("rediss://cache.acme.io?ssl_cert_reqs=none", .require),
        ("rediss://cache.acme.io?ssl_cert_reqs=CERT_NONE", .require), ("rediss://cache.acme.io?ssl_cert_reqs=required", .verifyFull),
        ("rediss://cache.acme.io?ssl_check_hostname=false", .verifyCA), ("rediss://cache.acme.io?tls=false", .verifyFull),
        ("rediss://localhost", .verifyFull),
        // MongoDB
        ("mongodb://mongo.acme.io/?tls=true", .verifyFull), ("mongodb://mongo.acme.io/?ssl=true", .verifyFull),
        ("mongodb://mongo.acme.io/?tls=true&tlsAllowInvalidCertificates=true", .require),
        ("mongodb://mongo.acme.io/?tls=true&tlsInsecure=true", .require),
        ("mongodb://mongo.acme.io/?tls=true&tlsAllowInvalidHostnames=true", .verifyCA),
        ("mongodb+srv://c0.mongodb.net/?tls=false", .disable), ("mongodb+srv://c0.mongodb.net/?tlsInsecure=true", .require),
    ] as [(String, TLSMode)])
    func modes(_ text: String, _ mode: TLSMode) throws {
        let config = try ConnectionStringParser.parse(text).config
        #expect(config.tls.mode == mode)
        #expect(config.options.isEmpty, "TLS parameters are translated, not kept")
    }

    @Test(arguments: ["localhost", "LOCALHOST", "db.localhost", "127.0.0.1", "127.1.2.3", "[::1]", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]", "host.docker.internal"])
    func loopbackDefaultsToNoTLS(_ host: String) throws {
        #expect(try ConnectionStringParser.parse("postgres://\(host)/x").config.tls.mode == .disable)
        #expect(try ConnectionStringParser.parse("mysql://\(host)/x").config.tls.mode == .disable)
    }

    @Test(arguments: ["10.0.0.1", "128.0.0.1", "localhost.acme.io", "[::2]", "127.acme.io"])
    func remoteSQLDefaultsToPrefer(_ host: String) throws {
        #expect(try ConnectionStringParser.parse("postgres://\(host)/x").config.tls.mode == .prefer)
    }

    @Test func certificateAuthority() throws {
        for text in ["postgres://db.acme.io/x?sslmode=verify-full&sslrootcert=/etc/ca.pem", "mysql://db.acme.io/x?ssl-mode=VERIFY_IDENTITY&ssl-ca=%2Fetc%2Fca.pem",
                     "rediss://cache.acme.io?ssl_ca_certs=/etc/ca.pem", "mongodb://mongo.acme.io/?tls=true&tlsCAFile=/etc/ca.pem"] {
            #expect(try ConnectionStringParser.parse(text).config.tls == TLSConfig(mode: .verifyFull, caCertificatePath: "/etc/ca.pem"))
        }
        let unused = try ConnectionStringParser.parse("mysql://db.acme.io/x?ssl-mode=REQUIRED&ssl-ca=/etc/ca.pem")
        #expect(unused.config.tls == TLSConfig(mode: .require, caCertificatePath: "/etc/ca.pem"))
        #expect(note(unused, contains: "CA certificate is only checked"))
        let system = try ConnectionStringParser.parse("postgres://db.acme.io/x?sslrootcert=system")
        #expect(system.config.tls == TLSConfig(mode: .verifyFull))
    }

    /// libpq: with a root certificate, `require` is `verify-ca`. The app must not accept what psql refuses.
    @Test(arguments: ["sslmode=require", "sslmode=REQUIRE", "requiressl=1"])
    func requireWithACertificateAuthorityChecksIt(_ mode: String) throws {
        let parsed = try ConnectionStringParser.parse("postgres://db.acme.io/x?\(mode)&sslrootcert=/etc/ca.pem")
        #expect(parsed.config.tls == TLSConfig(mode: .verifyCA, caCertificatePath: "/etc/ca.pem"))
        #expect(note(parsed, contains: "verify-ca instead of require"))
        #expect(!note(parsed, contains: "only checked"))
    }

    @Test(arguments: ["sslmode=no-verify", "sslmode=require&trustServerCertificate=true", "ssl={\"rejectUnauthorized\":false}"])
    func refusingChecksWinsOverTheCertificateAuthority(_ mode: String) throws {
        let parsed = try ConnectionStringParser.parse("postgres://db.acme.io/x?\(mode)&sslrootcert=/etc/ca.pem")
        #expect(parsed.config.tls == TLSConfig(mode: .require, caCertificatePath: "/etc/ca.pem"))
        #expect(note(parsed, contains: "only checked"))
        #expect(!note(parsed, contains: "instead of require"))
    }

    @Test func unknownModeIsStrictAndReported() throws {
        let parsed = try ConnectionStringParser.parse("postgres://db.acme.io/x?sslmode=verify-ful")
        #expect(parsed.config.tls.mode == .verifyFull)
        #expect(note(parsed, contains: "sslmode"))
    }

    // MARK: Checks that the text asks for

    /// PyMySQL, the clients of TiDB and MariaDB, and others that name each check apart. A public authority proves nothing without the name (SVC-2).
    @Test(arguments: [
        ("mysql+pymysql://db.acme.io/x?ssl_verify_cert=true&ssl_verify_identity=true", .verifyFull), ("mysql+pymysql://db.acme.io/x?ssl_verify_cert=true", .verifyFull),
        ("mysql+pymysql://db.acme.io/x?ssl_verify_cert=True&ssl_verify_identity=True", .verifyFull), ("mysql://localhost/x?ssl_verify_identity=true", .verifyFull),
        ("mysql://db.acme.io/x?ssl-mode=REQUIRED&ssl_verify_identity=true", .verifyFull), ("mysql://db.acme.io/x?ssl-mode=VERIFY_CA&ssl_verify_identity=1", .verifyFull),
        ("mysql://db.acme.io/x?ssl_ca=/a/ca.pem&ssl_verify_cert=true", .verifyCA), ("mysql://db.acme.io/x?ssl_ca=/a/ca.pem&ssl_verify_cert=true&ssl_verify_identity=true", .verifyFull),
        ("mysql://db.acme.io/x?ssl_ca=/a/ca.pem&ssl-mode=REQUIRED&ssl_verify_cert=true", .verifyCA), ("mysql://db.acme.io/x?ssl_ca=/a/ca.pem&ssl_check_hostname=true", .verifyFull),
        ("jdbc:mariadb://db.acme.io/x?ssl-verify-server-cert=true", .verifyFull), ("mysql+mysqldb://db.acme.io/x?ssl_cert_reqs=CERT_REQUIRED", .verifyFull),
        ("mysql://db.acme.io/x?rejectUnauthorized=true", .verifyFull), ("mysql://db.acme.io/x?ssl=true&rejectUnauthorized=false", .require),
        // Of two that say the opposite.
        ("mysql://db.acme.io/x?trustServerCertificate=true&ssl_verify_identity=true", .verifyFull),
        // A “no” does not turn anything on, and does not turn off what is there.
        ("mysql://db.acme.io/x?ssl_verify_cert=false&ssl_verify_identity=false", .prefer), ("mysql://db.acme.io/x?ssl-mode=REQUIRED&ssl_verify_cert=0", .require),
        ("mysql://db.acme.io/x?ssl_ca=/a/ca.pem&ssl_verify_identity=false", .verifyCA), ("jdbc:mariadb://localhost/x?ssl-verify-server-cert=0", .disable),
        ("postgres://db.acme.io/x?sslmode=verify-ca", .verifyCA),
    ] as [(String, TLSMode)])
    func checksOfOtherClients(_ text: String, _ mode: TLSMode) throws {
        let config = try ConnectionStringParser.parse(text).config
        #expect(config.tls.mode == mode && config.options.isEmpty && config.parameterProblems.isEmpty)
    }

    /// Two parameters, and the first one is not the one that asks for the checks. Prisma and Node write theirs next to the one of the panel.
    @Test(arguments: [
        ("postgresql://u:p@db.acme.io:5432/app?sslmode=require&sslaccept=strict", .verifyFull), ("postgresql://db.acme.io/app?sslaccept=strict&sslmode=require", .verifyFull),
        ("mysql://db.acme.io/app?sslmode=REQUIRED&sslaccept=strict", .verifyFull), ("mysql://db.acme.io/app?ssl-mode=REQUIRED&ssl={\"rejectUnauthorized\":true}", .verifyFull),
        ("postgres://db.acme.io/app?sslmode=prefer&ssl=verify-full", .verifyFull), ("postgres://db.acme.io/app?sslmode=allow&sslaccept=strict", .verifyFull),
        ("postgres://db.acme.io/app?sslmode=disable&sslaccept=strict", .verifyFull), ("postgres://db.acme.io/app?sslmode=verify-ca&ssl=verify-full&sslrootcert=/a/ca.pem", .verifyFull),
        ("postgres://db.acme.io/app?sslmode=require&ssl=verify-ca&sslrootcert=/a/ca.pem", .verifyCA), ("mysql://db.acme.io/app?sslMode=REQUIRED&ssl-mode=VERIFY_IDENTITY", .verifyFull),
        ("mysql://db.acme.io/app?ssl_verify_identity=false&sslVerifyIdentity=true", .verifyFull),
        // Without TLS, nothing of it is checked.
        ("mongodb://db.acme.io/?ssl=false&tls=true", .verifyFull), ("jdbc:mysql://db.acme.io/app?useSSL=false&requireSSL=true", .require), ("postgres://db.acme.io/app?sslmode=prefer&requiressl=1", .require),
    ] as [(String, TLSMode)])
    func ofTwoTheOneThatProtects(_ text: String, _ mode: TLSMode) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.tls.mode == mode && parsed.config.options.isEmpty && parsed.config.parameterProblems.isEmpty)
        #expect(note(parsed, contains: "The one that protects more is used.") || text.contains("erify"))
    }

    @Test(arguments: [
        ("postgres://db.acme.io/app?sslmode=require&ssl=true&tls=1", .require), ("postgres://db.acme.io/app?sslmode=require&sslaccept=accept_invalid_certs", .require),
        ("postgres://db.acme.io/app?sslmode=disable&sslaccept=accept_invalid_certs", .disable), ("mysql://db.acme.io/app?ssl-mode=REQUIRED&ssl={\"rejectUnauthorized\":false}", .require),
        ("postgres://db.acme.io/app?sslmode=verify-full&sslaccept=accept_invalid_certs", .verifyFull), ("jdbc:mysql://db.acme.io/app?useSSL=false&requireSSL=false&verifyServerCertificate=false", .disable),
    ] as [(String, TLSMode)])
    func aFlagSaysLessThanAMode(_ text: String, _ mode: TLSMode) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.tls.mode == mode && parsed.config.options.isEmpty && !note(parsed, contains: "protects more"))
    }

    /// For a client, Python does the same with both.
    @Test func optionalChecksAreChecks() throws { #expect(try ConnectionStringParser.parse("rediss://cache.acme.io?ssl_cert_reqs=optional").config.tls.mode == .verifyFull) }

    /// The bundle of public authorities, wherever each system has it: with it, only the name says who the server is.
    @Test(arguments: [
        "/etc/ssl/cert.pem", "/private/etc/ssl/cert.pem", "/opt/homebrew/etc/openssl@3/cert.pem", "/opt/homebrew/etc/ca-certificates/cert.pem", "/usr/local/etc/openssl@3/cert.pem",
        "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "//etc/ssl/cert.pem", "/etc/./ssl//cert.pem", "/opt/homebrew/share/ca-certificates/cacert.pem", "/Users/ana/app/.venv/lib/python3.13/site-packages/certifi/cacert.pem",
    ])
    func publicAuthoritiesNeedTheName(_ path: String) throws {
        for text in ["mysql+pymysql://ana:pw@gateway01.us-east-1.prod.aws.tidbcloud.com:4000/test?ssl_ca=\(path)&ssl_verify_cert=true&ssl_verify_identity=true", "mysql://db.acme.io/x?ssl_ca=\(path)",
                     "mysql://db.acme.io/x?ssl-mode=VERIFY_CA&ssl-ca=\(path)", "postgres://db.acme.io/x?sslmode=verify-ca&sslrootcert=\(path)", "postgres://db.acme.io/x?sslmode=require&sslrootcert=\(path)",
                     "psql 'host=db.acme.io sslmode=verify-ca sslrootcert=\(path)'", "mysql -h db.acme.io --ssl-ca=\(path) --ssl-mode=VERIFY_CA"] {
            let parsed = try ConnectionStringParser.parse(text)
            #expect(parsed.config.tls == TLSConfig(mode: .verifyFull) && parsed.config.options.isEmpty && note(parsed, contains: "ones of this Mac"), "\(text)")
        }
    }
}
