import DBCore
import Foundation
import Testing

@Suite("Connection strings: surrounding text")
struct ConnectionStringNoiseTests {
    @Test(arguments: [
        "postgres://ana:pw@db.acme.io/shop",
        "  \n\tpostgres://ana:pw@db.acme.io/shop \r\n\n",
        "\"postgres://ana:pw@db.acme.io/shop\"",
        "'postgres://ana:pw@db.acme.io/shop'",
        "`postgres://ana:pw@db.acme.io/shop`",
        "“postgres://ana:pw@db.acme.io/shop”",
        "<postgres://ana:pw@db.acme.io/shop>",
        "DATABASE_URL=postgres://ana:pw@db.acme.io/shop",
        "DATABASE_URL=\"postgres://ana:pw@db.acme.io/shop\"",
        "DATABASE_URL = 'postgres://ana:pw@db.acme.io/shop'",
        "export DATABASE_URL=postgres://ana:pw@db.acme.io/shop",
        "export DATABASE_URL='postgres://ana:pw@db.acme.io/shop';",
        "DATABASE_URL: postgres://ana:pw@db.acme.io/shop",
        "DATABASE_URL=postgres://ana:pw@db.acme.io/shop # primary",
        "{\"url\": \"postgres://ana:pw@db.acme.io/shop\"}",
        "\"{\\\"url\\\":\\\"postgres://ana:pw@db.acme.io/shop\\\"}\"",
        "postgres://ana:pw@db.acme.io/shop\\",
        "psql postgres://ana:pw@db.acme.io/shop",
        "psql \"postgres://ana:pw@db.acme.io/shop\" -c 'select 1'",
        "pg_dump postgres://ana:pw@db.acme.io/shop --file x@y.sql",
        "url := \"postgres://ana:pw@db.acme.io/shop\",",
        "postgres://ana:pw@db.acme.io/shop;",
        "'postgres://ana:pw@db.acme.io/shop",
        "postgres://ana:pw@db.acme.io/shop\"",
        "\u{FEFF}postgres://ana:pw@db.acme.io/shop\u{200B}",
        "\u{A0}postgres://ana:pw@db.acme.io/shop\u{A0}",
        "NODE_ENV=production\nDATABASE_URL=postgres://ana:pw@db.acme.io/shop\nPORT=3000\n",
        "# DATABASE_URL=postgres://old:old@old.acme.io/old\nDATABASE_URL=postgres://ana:pw@db.acme.io/shop",
        "see https://acme.io/wiki and postgres://ana:pw@db.acme.io/shop",
    ])
    func uriInsideNoise(_ text: String) throws {
        try Expected(text, .postgres, "db.acme.io:5432", user: "ana", password: "pw", database: "shop", tls: .prefer).check()
    }

    @Test func jdbcInsideQuotes() throws {
        try Expected("spring.datasource.url=\"jdbc:postgresql://db.acme.io/shop?user=ana\"", .postgres, "db.acme.io:5432", user: "ana",
                     database: "shop", tls: .prefer).check()
    }

    @Test func quotesInsideTheValueDoNotEndIt() throws {
        try Expected("\"postgres://ana:p\"w@db.acme.io/shop\"", .postgres, "db.acme.io:5432", user: "ana", password: "p\"w", database: "shop",
                     tls: .prefer).check()
        try Expected("DATABASE_URL='mysql://ana:pw@db.acme.io/shop?ssl={\"rejectUnauthorized\":true}'", .mysql, "db.acme.io:3306", user: "ana",
                     password: "pw", database: "shop", tls: .verifyFull).check()
    }

    @Test func spacesInThePassword() throws {
        try Expected("postgres://ana:my pass@db.acme.io/shop", .postgres, "db.acme.io:5432", user: "ana", password: "my pass", database: "shop",
                     tls: .prefer).check()
        try Expected("\"postgres://ana:my pass@db.acme.io/shop\"", .postgres, "db.acme.io:5432", user: "ana", password: "my pass",
                     database: "shop", tls: .prefer).check()
    }

    @Test func severalConnectionStringsUseTheFirst() throws {
        let parsed = try ConnectionStringParser.parse("A=postgres://one.acme.io/a\nB=redis://two.acme.io")
        #expect(parsed.config.primaryHost.host == "one.acme.io")
        #expect(note(parsed, contains: "more than one connection string"))
    }

    @Test func commentedLinesAreNotAnotherConnection() throws {
        let parsed = try ConnectionStringParser.parse("# A=postgres://old.acme.io/a\nA=postgres://new.acme.io/a")
        #expect(parsed.config.primaryHost.host == "new.acme.io")
        #expect(!note(parsed, contains: "more than one connection string"))
    }

    // MARK: libpq

    @Test(arguments: [
        "host=db.acme.io port=5433 dbname=shop user=ana password=pw",
        "host = db.acme.io  port = 5433\ndbname = shop\n\tuser = ana password = pw\n",
        "host='db.acme.io' port='5433' dbname='shop' user='ana' password='pw'",
        "\"host=db.acme.io port=5433 dbname=shop user=ana password=pw\"",
        "DATABASE_URL=\"host=db.acme.io port=5433 dbname=shop user=ana password=pw\"",
        "DATABASE_URL=host=db.acme.io port=5433 dbname=shop user=ana password=pw",
        "export PGCONN='host=db.acme.io port=5433 dbname=shop user=ana password=pw'",
        "psql \"host=db.acme.io port=5433 dbname=shop user=ana password=pw\" -c 'select 1'",
        "psql 'user=ana password=pw host=db.acme.io port=5433 dbname=shop'",
        "NODE_ENV=production\nDSN=\"host=db.acme.io port=5433 dbname=shop user=ana password=pw\"",
        "host=db.acme.io port=5433 dbname=shop user=ana password=pw # primary",
        "hostaddr=db.acme.io port=5433 dbname=shop user=ana password=pw",
    ])
    func libpq(_ text: String) throws {
        try Expected(text, .postgres, "db.acme.io:5433", user: "ana", password: "pw", database: "shop", tls: .prefer).check()
    }

    @Test(arguments: [
        (#"host=db.acme.io password='my pass'"#, "my pass"),
        (#"host=db.acme.io password='it\'s'"#, "it's"),
        (#"host=db.acme.io password='a\\b'"#, #"a\b"#),
        (#"host=db.acme.io password=a\ b"#, "a b"),
        (#"host=db.acme.io password=a\'b"#, "a'b"),
        (#"host=db.acme.io password=a'b"#, "a'b"),
        (#"host=db.acme.io password=a=b@c%20d"#, "a=b@c%20d"),
        (#"password='x=y host=z' host=db.acme.io"#, "x=y host=z"),
        (#"password=trailing\ host=db.acme.io host=db.acme.io"#, "trailing host=db.acme.io"),
    ])
    func libpqQuoting(_ text: String, _ password: String) throws {
        let config = try ConnectionStringParser.parse(text).config
        #expect(config.password == password)
        #expect(config.primaryHost.host == "db.acme.io")
    }

    @Test(arguments: ["host=db.acme.io password='' user=ana", "host=db.acme.io password= user=ana"])
    func libpqEmptyValues(_ text: String) throws {
        try Expected(text, .postgres, "db.acme.io:5432", user: "ana", tls: .prefer).check()
    }

    @Test func libpqDetails() throws {
        try Expected("host=::1 dbname=shop", .postgres, "[::1]:5432", database: "shop", tls: .disable).check()
        try Expected("host=db.acme.io sslmode=verify-ca sslrootcert=/tmp/ca.pem application_name='my app' target_session_attrs=any", .postgres,
                     "db.acme.io:5432", tls: .verifyCA, options: ["application_name": "my app", "target_session_attrs": "any"]).check()
        let several = try Expected("host=a.acme.io,b.acme.io port=5433,5434", .postgres, "a.acme.io:5433", tls: .prefer).check()
        #expect(note(several, contains: "Only the first host"))
        let socket = try Expected("host=/tmp dbname=shop", .postgres, "localhost:5432", database: "shop", tls: .disable).check()
        #expect(note(socket, contains: "Unix sockets"))
        let missing = try Expected("dbname=shop", .postgres, "localhost:5432", database: "shop", tls: .disable).check()
        #expect(note(missing, contains: "no host"))
    }

    // MARK: Bare addresses

    @Test func bareAddresses() throws {
        try Expected("mc.acme.io:11211", .memcached, "mc.acme.io:11211", tls: .disable).check()
        try Expected(" 'localhost:11211'\n", .memcached, "localhost:11211", tls: .disable).check()
        try Expected("MEMCACHED_HOST=10.0.0.4:11211", .memcached, "10.0.0.4:11211", tls: .disable).check()
        try Expected("[::1]:6379", .redis, "[::1]:6379", tls: .disable).check()
        try Expected("db.acme.io:5432", .postgres, "db.acme.io:5432", tls: .prefer).check()
    }

    @Test(arguments: ["select * from users where user='x'", "a:11211 b", "12:30", "key=value", "error: host not found", "http://localhost:11211"])
    func otherTextIsNotTaken(_ text: String) { #expect(!ConnectionStringParser.canParse(text)) }
}
