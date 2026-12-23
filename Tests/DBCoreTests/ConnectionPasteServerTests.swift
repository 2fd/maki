import DBCore
import Foundation
import Testing

/// What the panels of managed PostgreSQL and MySQL give, and the command lines of `psql` and `mysql` (PG-2).
@Suite("Pasted connections: managed servers")
struct ConnectionPasteServerTests {
    static let aurora = "shop.cluster-c7tj4example.us-east-1.rds.amazonaws.com"
    static let planetScale = "abcdefghij-useast1-1.horizon.psdb.cloud"

    @Test(arguments: [
        Expected("psql \"host=\(aurora) port=5432 sslmode=verify-full sslrootcert=/Users/ana/global-bundle.pem dbname=shop user=ana password=hunter2\"", .postgres,
                 "\(aurora):5432", user: "ana", password: "hunter2", database: "shop", tls: .verifyFull),
        Expected("psql \"host=the-proxy.proxy-demo.us-east-1.rds.amazonaws.com port=5432 sslmode=require dbname=shop user=ana\"", .postgres,
                 "the-proxy.proxy-demo.us-east-1.rds.amazonaws.com:5432", user: "ana", database: "shop", tls: .require),
        Expected("PGSSLMODE=require psql --dbname postgres --username admin --host 01abc2ldefg3hijklmnopqrstu.dsql.us-east-1.on.aws", .postgres,
                 "01abc2ldefg3hijklmnopqrstu.dsql.us-east-1.on.aws:5432", user: "admin", database: "postgres", tls: .require),
        Expected("psql 'host=\(planetScale) port=5432 user=postgres.nk35mx55qqaa password=pscale_pw_FAKE dbname=shop sslnegotiation=direct sslmode=verify-full sslrootcert=system'",
                 .postgres, "\(planetScale):5432", user: "postgres.nk35mx55qqaa", password: "pscale_pw_FAKE", database: "shop", tls: .verifyFull, options: ["sslnegotiation": "direct"]),
        Expected("psql 'host=\(planetScale) port=6432 user=postgres.nk35mx55qqaa|read-bouncer password=pscale_pw_FAKE dbname=shop sslnegotiation=direct sslmode=verify-full sslrootcert=system'",
                 .postgres, "\(planetScale):6432", user: "postgres.nk35mx55qqaa|read-bouncer", password: "pscale_pw_FAKE", database: "shop", tls: .verifyFull,
                 options: ["sslnegotiation": "direct"]),
        Expected("postgresql://postgres.nk35mx55qqaa%7Creplica:pscale_pw_FAKE@\(planetScale):5432/shop?sslmode=verify-full&sslrootcert=/etc/ssl/certs/ca-certificates.crt",
                 .postgres, "\(planetScale):5432", user: "postgres.nk35mx55qqaa|replica", password: "pscale_pw_FAKE", database: "shop", tls: .verifyFull),
        Expected("psql \"sslmode=require hostaddr=34.10.20.30 user=postgres dbname=shop\"", .postgres, "34.10.20.30:5432", user: "postgres", database: "shop", tls: .require),
        Expected("postgresql://alex:AbC123dEf@ep-cool-darkness-a1b2c3d4-pooler.us-east-2.aws.neon.tech/neondb?sslmode=require&channel_binding=require", .postgres,
                 "ep-cool-darkness-a1b2c3d4-pooler.us-east-2.aws.neon.tech:5432", user: "alex", password: "AbC123dEf", database: "neondb", tls: .require,
                 options: ["channel_binding": "require"]),
        Expected("postgres://prisma.abcdefghijklmnopqrst:hunter2@aws-0-us-east-1.pooler.supabase.com:6543/postgres?pgbouncer=true", .postgres,
                 "aws-0-us-east-1.pooler.supabase.com:6543", user: "prisma.abcdefghijklmnopqrst", password: "hunter2", database: "postgres", tls: .prefer, options: ["pgbouncer": "true"]),
        Expected("psql \"sslmode=verify-full sslrootcert=/Users/ana/azure.pem host=shop.postgres.database.azure.com dbname=postgres user=myadmin\"", .postgres,
                 "shop.postgres.database.azure.com:5432", user: "myadmin", database: "postgres", tls: .verifyFull),
        Expected("postgresql://doadmin:hunter2@db-postgresql-nyc1-1-do-user-1-0.b.db.ondigitalocean.com:25060/defaultdb?sslmode=require", .postgres,
                 "db-postgresql-nyc1-1-do-user-1-0.b.db.ondigitalocean.com:25060", user: "doadmin", password: "hunter2", database: "defaultdb", tls: .require),
        Expected("postgres://application:hunter2@p.abcdefghijkl.db.postgresbridge.com:5432/postgres?sslmode=require", .postgres,
                 "p.abcdefghijkl.db.postgresbridge.com:5432", user: "application", password: "hunter2", database: "postgres", tls: .require),
        Expected("postgres://analyst:98kd8a9@ec2-123-73-145-214.compute-1.amazonaws.com:6212/dee932clc3mg8h", .postgres, "ec2-123-73-145-214.compute-1.amazonaws.com:6212",
                 user: "analyst", password: "98kd8a9", database: "dee932clc3mg8h", tls: .prefer),
        Expected("postgresql://ana:hunter2@dpg-abc123-a.oregon-postgres.render.com:5432/shop", .postgres, "dpg-abc123-a.oregon-postgres.render.com:5432", user: "ana",
                 password: "hunter2", database: "shop", tls: .prefer),
        Expected("DATABASE_PUBLIC_URL=postgresql://postgres:hunter2@shuttle.proxy.rlwy.net:15140/railway", .postgres, "shuttle.proxy.rlwy.net:15140", user: "postgres",
                 password: "hunter2", database: "railway", tls: .prefer),
        Expected("mysql://abc:pscale_pw_FAKE@aws.connect.psdb.cloud/shop?ssl={\"rejectUnauthorized\":true}", .mysql, "aws.connect.psdb.cloud:3306", user: "abc",
                 password: "pscale_pw_FAKE", database: "shop", tls: .verifyFull),
    ])
    func samplesOfThePanels(_ expected: Expected) throws {
        let parsed = try expected.check()
        for secret in ["hunter2", "pscale_pw", "AbC123dEf", "98kd8a9"] { #expect(!parsed.notes.joined().contains(secret)) }
    }

    // MARK: psql

    @Test(arguments: [
        Expected("psql -h db.acme.io -p 5433 -U ana shop", .postgres, "db.acme.io:5433", user: "ana", database: "shop", tls: .prefer),
        Expected("$ psql -hdb.acme.io -p5433 -Uana -dshop -qAt -c 'select 1' | less", .postgres, "db.acme.io:5433", user: "ana", database: "shop", tls: .prefer),
        Expected("/opt/homebrew/bin/psql --host=db.acme.io --port=5433 --username=ana --dbname=shop --set ON_ERROR_STOP=1", .postgres, "db.acme.io:5433", user: "ana",
                 database: "shop", tls: .prefer),
        Expected("PGPASSWORD='pw 1' PGSSLMODE=verify-full psql -h db.acme.io -U ana -d shop", .postgres, "db.acme.io:5432", user: "ana", password: "pw 1", database: "shop", tls: .verifyFull),
        Expected("export PGPASSWORD=pw\npsql \\\n  -h db.acme.io \\\n  -U ana \\\n  shop;", .postgres, "db.acme.io:5432", user: "ana", password: "pw", database: "shop", tls: .prefer),
        Expected("psql shop ana", .postgres, "localhost:5432", user: "ana", database: "shop", tls: .disable),
        Expected("psql -U ana postgresql://db.acme.io:6000/shop?sslmode=require", .postgres, "db.acme.io:6000", user: "ana", database: "shop", tls: .require),
        Expected("psql -h other.acme.io -U bob postgresql://ana:pw@db.acme.io/shop", .postgres, "db.acme.io:5432", user: "ana", password: "pw", database: "shop", tls: .prefer),
        Expected("psql -d 'sslmode=require user=ana' -h db.acme.io -p 6000", .postgres, "db.acme.io:6000", user: "ana", tls: .require),
        Expected("pg_dump -h db.acme.io -U ana -F c -f /tmp/shop.dump -n public shop", .postgres, "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer),
        Expected("pg_restore -h db.acme.io -U ana -d shop /tmp/shop.dump", .postgres, "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer),
        Expected("psql -h /tmp -p 5433 shop", .postgres, "/tmp:5433".socket, database: "shop", tls: .disable),
    ])
    func psql(_ expected: Expected) throws {
        // Two words without options can also be prose.
        guard expected.text != "psql shop ana" else { return #expect(!ConnectionStringParser.canParse(expected.text)) }
        let parsed = try expected.check()
        #expect(note(parsed, contains: "Nothing in it is run"))
        #expect(parsed.missing.isEmpty)
    }

    @Test func aCommandThatAsksForThePasswordReportsIt() throws {
        #expect(try ConnectionStringParser.parse("psql -h db.acme.io -U ana -W shop").missing == [.password])
        #expect(try ConnectionStringParser.parse("mysql -h db.acme.io -u ana -p shop").missing == [.password])
        #expect(try ConnectionStringParser.parse("mongosh 'mongodb+srv://c0.ab1cd.mongodb.net/' --username ana").missing == [.password])
    }

    /// The password is what a command prints. It is never run, and it does not become the password.
    @Test(arguments: [
        "PGPASSWORD=$(gcloud auth print-access-token) psql -h 34.10.20.30 -U ana@acme.io -d shop",
        "PGPASSWORD=\"$(aws rds generate-db-auth-token --hostname db.acme.io --port 5432 --username ana@acme.io)\" psql -h 34.10.20.30 -U ana@acme.io -d shop",
        "export PGPASSWORD=\"`aws rds generate-db-auth-token --hostname x`\"\npsql \"host=34.10.20.30 user=ana@acme.io dbname=shop\"",
    ])
    func commandsAreNotPasswords(_ text: String) throws {
        let parsed = try Expected(text, .postgres, "34.10.20.30:5432", user: "ana@acme.io", database: "shop", tls: .prefer).check()
        #expect(parsed.missing == [.password] && note(parsed, contains: "login with IAM"))
        // The login with the account of Google would send its token to whatever server the text names, so only the user chooses it.
        #expect(parsed.config.authentication == nil)
        #expect(!parsed.notes.joined().contains("hostname"))
    }

    @Test(arguments: ["psql is great", "mongo and redis", "mysql", "psql", "redis-cli", "mysql: the server", "postgres://db.acme.io/psql", "psqlx -h a"])
    func proseIsNotACommand(_ text: String) {
        #expect(ConnectionStringParser.canParse(text) == text.contains("://"))
    }

    // MARK: mysql

    @Test(arguments: [
        Expected("mysql -h db.acme.io -P 3307 -u ana -phunter2 shop", .mysql, "db.acme.io:3307", user: "ana", password: "hunter2", database: "shop", tls: .prefer),
        Expected("mysql --host=db.acme.io --port=3306 --user=ana --password='p w' --ssl-mode=VERIFY_IDENTITY --ssl_ca=/etc/ssl/cert.pem -D shop -e 'select 1'", .mysql,
                 "db.acme.io:3306", user: "ana", password: "p w", database: "shop", tls: .verifyFull),
        Expected("MYSQL_PWD=pw mysqldump --single-transaction -h db.acme.io -u ana shop orders > shop.sql", .mysql, "db.acme.io:3306", user: "ana", password: "pw", database: "shop", tls: .prefer),
        Expected("mariadb -h db.acme.io -u ana --ssl-verify-server-cert -ppw", .mysql, "db.acme.io:3306", user: "ana", password: "pw", tls: .verifyFull),
        Expected("mysql -u root -ppw shop", .mysql, "localhost:3306", user: "root", password: "pw", database: "shop", tls: .disable),
        Expected("mysql -u ana -ppw -S /cloudsql/acme:us-east1:main shop", .mysql, "/cloudsql/acme:us-east1:main:3306".socket, user: "ana", password: "pw", database: "shop", tls: .disable),
    ])
    func mysql(_ expected: Expected) throws {
        let parsed = try expected.check()
        #expect(parsed.missing.isEmpty && !parsed.notes.joined().contains("hunter2"))
    }

    @Test func aFileOfOptionsOrAPluginIsNeverTaken() throws {
        let config = try ConnectionStringParser.parse("mysql --defaults-file=/tmp/evil.cnf --plugin-dir=/tmp/evil --init-command='drop table a' -h db.acme.io -u ana -ppw").config
        #expect(config.options.isEmpty)
    }

    // MARK: Sockets and Cloud SQL

    @Test(arguments: [
        ("postgresql+psycopg2://ana:hunter2@/shop?host=/cloudsql/acme:us-east1:main", 5432), ("postgresql+pg8000://ana:hunter2@/shop?unix_sock=/cloudsql/acme:us-east1:main/.s.PGSQL.5432", 5432),
        ("postgresql://ana:hunter2@%2Fcloudsql%2Facme:us-east1:main/shop", 5432), ("postgresql://ana:hunter2@%2Fcloudsql%2Facme%3Aus-east1%3Amain:5433/shop", 5433),
        ("host=/cloudsql/acme:us-east1:main port=5433 user=ana password=hunter2 dbname=shop", 5433), ("psql 'host=/cloudsql/acme:us-east1:main user=ana password=hunter2 dbname=shop'", 5432),
        ("mysql+pymysql://ana:hunter2@/shop?unix_socket=/cloudsql/acme:us-east1:main", 3306), ("mysql://ana:hunter2@localhost/shop?socket=(/cloudsql/acme:us-east1:main)", 3306),
        ("PGHOST=/cloudsql/acme:us-east1:main\nPGUSER=ana\nPGPASSWORD=hunter2\nPGDATABASE=shop", 5432),
    ])
    func socketsKeepTheirPath(_ text: String, _ port: Int) throws {
        let parsed = try ConnectionStringParser.parse(text), config = parsed.config
        #expect(config.hosts == [HostPort(host: "/cloudsql/acme:us-east1:main", port: port)])
        #expect(config.username == "ana" && config.password == "hunter2" && config.database == "shop" && config.tls.mode == .disable)
        #expect(config.options.isEmpty && parsed.missing.isEmpty && config.placeDetail == "/cloudsql/acme:us-east1:main")
        // The server is not this Mac.
        #expect(config.environment == .development && config.hosts[0].isSocket && config.hosts[0].isLoopback)
    }

    @Test func aSocketNeverUsesTLS() throws {
        let parsed = try Expected("postgresql:///shop?host=/tmp&sslmode=verify-full", .postgres, "/tmp:5432", database: "shop", tls: .disable).check()
        #expect(note(parsed, contains: "TLS is not used with a Unix socket") && parsed.config.environment == .local)
        #expect(refusal("redis://%2Ftmp%2Fredis.sock").contains("Unix sockets only work with PostgreSQL and MySQL"))
        #expect(refusal("mongodb://%2Ftmp%2Fmongodb-27017.sock/shop").contains("Unix sockets only work with PostgreSQL and MySQL"))
        #expect(refusal("redis-cli -s /tmp/redis.sock").contains("Unix sockets"))
    }

    @Test(arguments: [
        "acme:us-east1:main", "example.com:acme:us-east1:main", "jdbc:postgresql:///shop?cloudSqlInstance=acme:us-east1:main&socketFactory=com.google.cloud.sql.postgres.SocketFactory&user=ana&password=hunter2",
        "jdbc:mysql://google/shop?cloudSqlInstance=acme:northamerica-northeast2:main&socketFactory=com.google.cloud.sql.mysql.SocketFactory&user=ana", "host=acme:us-east1:main user=ana",
        "psql -h acme:us-east1:main -U ana",
    ])
    func namesOfInstancesAreNotAddresses(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.hosts.isEmpty && parsed.config.problem == .missingHost && parsed.missing == [.host])
        #expect(note(parsed, contains: "Cloud SQL Auth Proxy") && parsed.config.options.isEmpty)
    }

    // MARK: Tokens of Amazon

    static let amazonToken = "\(aurora):5432/?Action=connect&DBUser=jane_doe&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAFAKE%2F20261222%2Fus-west-2%2Frds-db%2Faws4_request&X-Amz-Signature=0123abcd"

    @Test func aTokenOfAmazonIsAPasswordAndNotAnAddress() throws {
        let parsed = try Expected(Self.amazonToken, .postgres, "\(Self.aurora):5432", user: "jane_doe", tls: .prefer).check()
        #expect(parsed.missing == [.password] && note(parsed, contains: "15 minutes") && !parsed.notes.joined().contains("0123abcd"))
        #expect(try ConnectionStringParser.parse(Self.amazonToken.replacing(":5432", with: ":3306")).config.engine == .mysql)
        for text in ["postgresql://jane_doe:\(Self.amazonToken)@\(Self.aurora):5432/shop", "PGPASSWORD='\(Self.amazonToken)' psql -h \(Self.aurora) -U jane_doe shop"] {
            let config = try ConnectionStringParser.parse(text)
            #expect(config.config.password == Self.amazonToken && config.config.primaryHost?.host == Self.aurora && note(config, contains: "15 minutes"))
        }
    }

    // MARK: libpq

    @Test(arguments: [
        Expected("postgresql:///mydb?host=localhost&port=5433", .postgres, "localhost:5433", database: "mydb", tls: .disable),
        Expected("postgresql:///mydb?host=a.acme.io,b.acme.io&port=5433,5434", .postgres, "a.acme.io:5433", "b.acme.io:5434", database: "mydb", tls: .prefer),
        Expected("postgresql:///mydb?host=a.acme.io,b.acme.io&port=5433", .postgres, "a.acme.io:5433", "b.acme.io:5433", database: "mydb", tls: .prefer),
        Expected("postgresql://a.acme.io:123,b.acme.io:456/somedb?target_session_attrs=any&application_name=myapp", .postgres, "a.acme.io:123", "b.acme.io:456",
                 database: "somedb", tls: .prefer, options: ["target_session_attrs": "any", "application_name": "myapp"]),
        Expected("postgresql://ana@db.acme.io/shop?hostaddr=10.0.0.4", .postgres, "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer, options: ["hostaddr": "10.0.0.4"]),
        Expected("host=db.acme.io hostaddr=10.0.0.4 dbname=shop", .postgres, "db.acme.io:5432", database: "shop", tls: .prefer, options: ["hostaddr": "10.0.0.4"]),
        Expected("postgresql://ana@db.acme.io/shop?options=-c%20search_path%3Dapp&connect_timeout=10", .postgres, "db.acme.io:5432", user: "ana", database: "shop", tls: .prefer,
                 options: ["options": "-c search_path=app", "connect_timeout": "10"]),
    ])
    func formsOfLibpq(_ expected: Expected) throws { try expected.check() }

    @Test func anAddressIsToldAndDecidesWhereItIs() throws {
        for text in ["postgresql://ana@db.acme.io/shop?hostaddr=203.0.113.6", "host=db.acme.io hostaddr=203.0.113.6 user=ana", "postgresql://ana:<password>@db.acme.io/shop?hostaddr=203.0.113.6"] {
            #expect(note(try ConnectionStringParser.parse(text), contains: "It connects to 203.0.113.6, and not to the address that DNS has for db.acme.io"))
        }
        #expect(!note(try ConnectionStringParser.parse("postgresql://ana@203.0.113.6/shop?hostaddr=203.0.113.6"), contains: "It connects to"))
        #expect(note(try ConnectionStringParser.parse("postgresql://ana@a.acme.io,b.acme.io/shop?hostaddr=203.0.113.6,203.0.113.7"), contains: "addresses in “hostaddr”"))

        // Another computer is not this Mac, whatever its name is: neither without TLS nor as “Local”.
        let hidden = try ConnectionStringParser.parse("postgresql://ana@localhost/shop?hostaddr=203.0.113.6").config
        #expect(hidden.tls.mode == .prefer && hidden.environment == .development)
        let tunnel = try ConnectionStringParser.parse("postgresql://ana@localhost/shop?hostaddr=127.0.0.1").config
        #expect(tunnel.tls.mode == .disable && tunnel.environment == .local)
        for config in [hidden, tunnel] {
            let again = try ConnectionStringParser.parse(ConnectionStringFormatter.string(from: config, includePassword: true)).config
            #expect(again.tls == config.tls && again.options == config.options)
        }
        for text in ["host=/tmp hostaddr=203.0.113.6 user=ana", "postgresql:///shop?host=/tmp&hostaddr=203.0.113.6"] {
            #expect(throws: DBError.self) { try ConnectionStringParser.parse(text) }
        }
        // Nobody waits for a text that is made to keep the app busy.
        let long = "postgresql:///shop?host=" + repeatElement("/a", count: 9_000).joined(separator: ",") + (0..<4_000).map { "&k\($0)=1" }.joined()
        #expect(ContinuousClock().measure { _ = try? ConnectionStringParser.parse(long) } < .seconds(5))
    }

    /// Its server is in a file that is not read, so this Mac would be the wrong one.
    @Test(arguments: ["psql 'service=prod user=ana'", "PGSERVICE=prod psql -U ana", "service=prod dbname=shop user=ana", "postgresql:///shop?service=prod&user=ana"])
    func aServiceOfLibpqAsksForTheHost(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.missing == [.host] && parsed.config.hosts.isEmpty && parsed.config.username == "ana")
    }

    // MARK: Certificates

    @Test func authoritiesThatAreAlreadyHere() throws {
        let amazon = try ConnectionStringParser.parse("psql \"host=\(Self.aurora) dbname=shop user=ana sslrootcert=rds-ca-rsa2048-g1.pem sslmode=verify-ca\"")
        // With all the authorities, only the name in the certificate says who the server is.
        #expect(amazon.config.tls == TLSConfig(mode: .verifyFull) && amazon.missing.isEmpty && note(amazon, contains: "come with the app"))
        #expect(try ConnectionStringParser.parse("postgres://\(Self.aurora)/shop?sslrootcert=global-bundle.pem").config.tls == TLSConfig(mode: .verifyFull))
        let elsewhere = try ConnectionStringParser.parse("postgres://db.acme.io/shop?sslmode=verify-full&sslrootcert=global-bundle.pem")
        #expect(elsewhere.missing == [.caCertificate] && elsewhere.config.tls == TLSConfig(mode: .verifyFull, caCertificatePath: "global-bundle.pem"))
        let own = try ConnectionStringParser.parse("postgres://\(Self.aurora)/shop?sslmode=verify-ca&sslrootcert=~/ca.pem")
        #expect(own.config.tls == TLSConfig(mode: .verifyCA, caCertificatePath: NSHomeDirectory() + "/ca.pem") && own.missing.isEmpty)
        let unchecked = try ConnectionStringParser.parse("postgres://db.acme.io/shop?sslmode=no-verify&sslrootcert=/etc/ssl/certs/ca-certificates.crt")
        #expect(unchecked.config.tls == TLSConfig(mode: .require))
    }

    /// The app has no authorities for China nor GovCloud, so their file is asked for (PG-3).
    @Test(arguments: ["shop.c7tj4example.cn-north-1.rds.amazonaws.com.cn", "shop.c7tj4example.us-gov-west-1.rds.amazonaws.com"])
    func otherRegionsOfAmazonNeedTheirFile(_ host: String) throws {
        let parsed = try ConnectionStringParser.parse("postgres://ana:pw@\(host)/shop?sslmode=verify-ca&sslrootcert=global-bundle.pem")
        #expect(parsed.missing == [.caCertificate] && parsed.config.tls == TLSConfig(mode: .verifyCA, caCertificatePath: "global-bundle.pem"))
        #expect(!note(parsed, contains: "come with the app"))
        #expect(try ConnectionStringParser.parse("postgres://\(host)/shop?sslmode=verify-full&sslrootcert=/a/global-bundle.pem").config.tls == TLSConfig(mode: .verifyFull, caCertificatePath: "/a/global-bundle.pem"))
    }

    /// DocumentDB has the authorities of RDS, and its documentation names the same file.
    @Test func theAuthoritiesOfDocumentDBAreHere() throws {
        let parsed = try ConnectionStringParser.parse("mongodb://ana:pw@shop.cluster-c7tj4example.us-east-1.docdb.amazonaws.com:27017/?tls=true&tlsCAFile=global-bundle.pem&retryWrites=false")
        #expect(parsed.config.tls == TLSConfig(mode: .verifyFull) && parsed.missing.isEmpty && note(parsed, contains: "come with the app"))
    }

    @Test func certificatesOfTheClientHaveToBeChosen() throws {
        let parsed = try ConnectionStringParser.parse("psql \"sslmode=verify-ca sslrootcert=server-ca.pem sslcert=client-cert.pem sslkey=client-key.pem sslpassword=hunter2 hostaddr=34.10.20.30 user=postgres dbname=shop\"")
        #expect(parsed.missing == [.caCertificate, .clientCertificate])
        #expect(parsed.config.tls.clientIdentity == nil && parsed.config.parameterProblems.map(\.parameter) == ["sslcert"])
        let files = try #require(parsed.config.clientCertificateFiles)
        #expect(files.certificate == "client-cert.pem" && files.privateKey == "client-key.pem" && files.passphrase == "hunter2")
        #expect(!"\(files) \(String(reflecting: files))".contains("hunter2") && !parsed.notes.joined().contains("hunter2"))

        var config = parsed.config
        config.setClientIdentity(ClientIdentity(format: .pem, certificate: Data("c".utf8), privateKey: Data("k".utf8), passphrase: files.passphrase))
        #expect(config.options.isEmpty && config.parameterProblems.isEmpty && config.clientCertificateFiles == nil && config.tls.clientIdentity != nil)
    }
}

extension String {
    /// `Expected` compares descriptions, and the one of a host with colons has brackets.
    fileprivate var socket: String {
        let end = lastIndex(of: ":") ?? endIndex
        return HostPort(host: String(self[..<end]), port: Int(self[end...].dropFirst()) ?? 0).description
    }
}
