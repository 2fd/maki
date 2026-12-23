import DBCore
@testable import DBStore
import Foundation
import Testing

@Suite struct StatementRedactorTests {
    private static let marker = StatementRedactor.marker

    struct Sample: Sendable, CustomTestStringConvertible {
        var engine: Engine?
        var statement: String
        /// Texts that must still be there, so that the history stays useful.
        var keeps: [String] = []
        var testDescription: String { "\(engine?.rawValue ?? "any"): \(statement)" }
        init(_ engine: Engine?, _ statement: String, keeps: [String] = []) {
            self.engine = engine
            self.statement = statement
            self.keeps = keeps
        }
    }

    /// Every sample hides the word `hunter2`.
    static let leaking: [Sample] = [
        // PostgreSQL
        .init(.postgres, "ALTER USER ada PASSWORD 'hunter2'", keeps: ["ALTER USER ada PASSWORD"]),
        .init(.postgres, "alter role \"Ada\" with encrypted password E'\\x41hunter2' valid until '2027-01-01'", keeps: ["\"Ada\""]),
        .init(.postgres, "CREATE ROLE ada LOGIN PASSWORD $$hunter2$$", keeps: ["CREATE ROLE ada LOGIN"]),
        .init(.postgres, "CREATE ROLE ada PASSWORD $tag$hunter2$tag$; SELECT 'kept'", keeps: ["SELECT 'kept'"]),
        .init(.postgres, "CREATE USER ada PASSWORD U&'hunter2'"),
        .init(.postgres, "CREATE USER ada PASSWORD /* 'decoy' */ 'hunter2'"),
        .init(.postgres, "CREATE USER ada PASSWORD -- it's here\n 'hunter2'"),
        .init(.postgres, "CREATE USER ada PASSWORD 'first'\n'hunter2'"),
        .init(.postgres, "CREATE USER ada PASSWORD 'it''s hunter2'"),
        .init(.postgres, "CREATE USER ada PASSWORD 'hunter2"),
        .init(.postgres, "ALTER USER ada PASSWORD hunter2; SELECT 1", keeps: ["SELECT 1"]),
        .init(.postgres, "ALTER USER ada PASSWORD \"hunter2\""),
        .init(.postgres, "CREATE USER MAPPING FOR ada SERVER files OPTIONS (user 'ada', password 'hunter2')", keeps: ["SERVER files", "user 'ada'"]),
        .init(.postgres, "CREATE SUBSCRIPTION s CONNECTION 'host=db user=ada password=hunter2 dbname=x' PUBLICATION p", keeps: ["host=db user=ada", "PUBLICATION p"]),
        .init(.postgres, "SELECT dblink_connect('host=db password=''hun ter hunter2''')"),
        .init(.postgres, "SELECT dblink('host=db password=a;hunter2', 'SELECT 1')"),
        .init(.postgres, "SELECT dblink_exec('c', 'ALTER USER ada PASSWORD ''hunter2''')", keeps: ["ALTER USER ada PASSWORD"]),
        .init(.postgres, "DO $$ BEGIN EXECUTE 'ALTER USER ada PASSWORD ''hunter2'''; END $$", keeps: ["DO $$ BEGIN EXECUTE"]),
        .init(.postgres, "DO $a$ BEGIN CREATE ROLE ada PASSWORD 'hunter2'; END $a$"),
        .init(.postgres, "SELECT * FROM users WHERE pw = crypt('hunter2', pw)", keeps: ["SELECT * FROM users WHERE pw = crypt("]),
        .init(.postgres, "SELECT pgp_sym_decrypt(card, 'hunter2') FROM cards", keeps: ["FROM cards"]),
        .init(.postgres, "UPDATE users SET name = 'Ada', password = 'hunter2' WHERE id = 7", keeps: ["name = 'Ada'", "WHERE id = 7"]),
        .init(.postgres, "UPDATE users SET \"passwordHash\" = md5('salt' || 'hunter2') WHERE id = 7", keeps: ["WHERE id = 7"]),
        .init(.postgres, "UPDATE users SET password = 'a' || 'hunter2'"),
        .init(.postgres, "SELECT 1 FROM users WHERE password IN ('a', 'hunter2')"),
        .init(.postgres, "INSERT INTO users (name, password, city) VALUES ('Ada', 'hunter2', 'London'), ('Bob', 'xhunter2', 'Paris')",
              keeps: ["'Ada'", "'London'", "'Bob'", "'Paris'"]),
        .init(.postgres, "INSERT INTO settings VALUES ('smtp_password', 'hunter2')", keeps: ["'smtp_password'"]),
        .init(.postgres, #"UPDATE hooks SET config = '{"password": "hunter2", "url": "x"}'"#, keeps: [#""url": "x""#]),
        .init(.postgres, "SELECT set_config('app.jwt_secret', 'hunter2', false)", keeps: ["app.jwt_secret"]),
        .init(.postgres, "SET app.api_key = 'hunter2'"),
        .init(.postgres, "COPY t FROM 's3://b/k' CREDENTIALS 'aws_access_key_id=x;aws_secret_access_key=hunter2'", keeps: ["'s3://b/k'"]),
        .init(.postgres, "COPY t FROM 's3://b/k' ACCESS_KEY_ID 'AKIA' SECRET_ACCESS_KEY 'hunter2'", keeps: ["'s3://b/k'"]),
        .init(.postgres, "SELECT 1 -- psql postgres://ada:hunter2@db/x", keeps: ["postgres://ada:", "@db/x"]),
        .init(.postgres, "SELECT 'postgres://ada:p@ss/hunter2@db/x'", keeps: ["@db/x"]),
        .init(.postgres, "/* ALTER USER ada PASSWORD 'hunter2' */ SELECT 1", keeps: ["SELECT 1"]),
        .init(.postgres, "UPDATE users SET password = \"hunter2\" WHERE id = 7", keeps: ["WHERE id = 7"]),
        // PostgreSQL: values that a list of columns announces, wherever it is.
        .init(.postgres, "EXPLAIN ANALYZE INSERT INTO users (id, password) VALUES (1, 'hunter2')", keeps: ["VALUES (1, "]),
        .init(.postgres, "EXPLAIN (ANALYZE, BUFFERS) INSERT INTO users (id, password) VALUES (1, 'hunter2')", keeps: ["VALUES (1, "]),
        .init(.postgres, "WITH x AS (SELECT 'kept') INSERT INTO public.users AS u (id, password) VALUES (1, 'hunter2') RETURNING 'id'", keeps: ["'kept'", "RETURNING 'id'"]),
        .init(.postgres, "WITH a AS (INSERT INTO t (password) VALUES ('x') RETURNING id), b AS (INSERT INTO u (id, password) VALUES (1, 'hunter2')) SELECT 'kept'",
              keeps: ["SELECT 'kept'"]),
        .init(.postgres, "INSERT INTO users (id, password) OVERRIDING SYSTEM VALUE VALUES (1, 'hunter2')", keeps: ["(1, "]),
        .init(.postgres, "INSERT INTO users (tags, password) VALUES (ARRAY['a', 'b'], 'hunter2')", keeps: ["ARRAY['a', 'b']"]),
        .init(.postgres, "INSERT INTO users (id, password) VALUES ('hunter2')"),
        .init(.postgres, "INSERT INTO users (id, password) VALUES (1, 'a') and (2, 'hunter2')"),
        .init(.postgres, "INSERT INTO t (id) VALUES (1) ON CONFLICT (id) DO UPDATE SET (login, password) = ('ada', 'hunter2')", keeps: ["('ada', "]),
        .init(.postgres, "MERGE INTO users u USING n ON u.id = n.id WHEN NOT MATCHED THEN INSERT (id, password) VALUES (n.id, 'hunter2')", keeps: ["VALUES (n.id, "]),
        .init(.postgres, "MERGE INTO u USING n ON true WHEN NOT MATCHED AND a THEN INSERT (password) VALUES ('x') WHEN NOT MATCHED THEN INSERT (id, password) VALUES (1, 'hunter2')",
              keeps: ["VALUES (1, "]),
        .init(.postgres, "UPDATE users SET (login, password) = ('ada', 'hunter2') WHERE city = 'Rome'", keeps: ["('ada', ", "'Rome'"]),
        .init(.postgres, "UPDATE users SET (login, password) = ROW ('ada', 'hunter2')", keeps: ["('ada', "]),
        .init(.postgres, "UPDATE users SET (login, password) = (SELECT 'ada', 'hunter2')", keeps: ["'ada'"]),
        .init(.postgres, "SELECT 1 FROM users WHERE (login, password) IN (('ada', 'a'), ('bob', 'hunter2'))", keeps: ["'ada'", "'bob'"]),
        .init(.postgres, "SELECT 1 FROM users WHERE lower(password) = 'hunter2'", keeps: ["lower(password) = "]),
        .init(.postgres, "WITH v (id, password) AS (VALUES (1, 'a'), (2, 'hunter2')) SELECT 'kept'", keeps: ["(2, ", "'kept'"]),
        .init(.postgres, "UPDATE users u SET password = v.password FROM (VALUES (7, 'hunter2')) AS v (id, password) WHERE city = 'Rome'", keeps: ["(7, ", "'Rome'"]),
        .init(.postgres, "UPDATE users SET password = CASE WHEN true THEN 'hunter2' END, city = 'Rome'", keeps: ["city = 'Rome'"]),
        .init(.postgres, "UPDATE users SET password = CASE id WHEN 1 THEN CASE WHEN a THEN 'x' END ELSE 'hunter2' END || 'hunter2', city = 'Rome'", keeps: ["city = 'Rome'"]),
        .init(.postgres, "UPDATE users SET password = u.salt || 'hunter2', city = 'Rome'", keeps: ["u.salt || ", "city = 'Rome'"]),
        .init(.postgres, "UPDATE users SET password = text 'hunter2'"),
        .init(.postgres, "UPDATE users SET password = U&'hunter2'"),
        .init(.postgres, "SELECT 1 FROM users WHERE password NOT IN ('a', 'hunter2')"),
        .init(.postgres, "INSERT INTO users (id, password) SELECT value, x FROM (VALUES (1, 'hunter2')) v", keeps: ["(1, "]),
        // MySQL
        .init(.mysql, "EXPLAIN INSERT INTO users (id, password) VALUES (1, 'hunter2')", keeps: ["VALUES (1, "]),
        .init(.mysql, "EXPLAIN FORMAT=JSON REPLACE LOW_PRIORITY INTO `users` PARTITION (p0, p1) (`id`, `password`) VALUES ROW(1, 'hunter2')", keeps: ["ROW(1, "]),
        .init(.mysql, "INSERT INTO users (id, password) VALUES (1, \"hunter2\") ON DUPLICATE KEY UPDATE city = 'Rome'", keeps: ["(1, ", "'Rome'"]),
        .init(.mysql, "UPDATE users SET password = CASE WHEN true THEN 'hunter2' END"),
        .init(.mysql, "CREATE USER 'ada'@'%' IDENTIFIED BY 'hunter2'", keeps: ["'ada'@'%'"]),
        .init(.mysql, "CREATE USER ada IDENTIFIED BY \"hunter2\""),
        .init(.mysql, "CREATE USER ada IDENTIFIED BY 'it\\'s hunter2'"),
        .init(.mysql, "CREATE USER ada IDENTIFIED BY 'a\\\\' 'hunter2'"),
        .init(.mysql, "CREATE USER ada IDENTIFIED WITH ed25519 AS 'hunter2'", keeps: ["ed25519"]),
        .init(.mysql, "CREATE USER ada IDENTIFIED VIA ed25519 USING PASSWORD('hunter2')"),
        .init(.mysql, "CREATE USER 'a'@'h' IDENTIFIED BY 'x', 'b'@'h' IDENTIFIED BY 'hunter2'", keeps: ["'a'@'h'", "'b'@'h'"]),
        .init(.mysql, "ALTER USER ada IDENTIFIED WITH caching_sha2_password BY 'new' REPLACE 'hunter2'", keeps: ["caching_sha2_password"]),
        .init(.mysql, "CREATE USER ada /*!50706 IDENTIFIED BY 'hunter2' */"),
        .init(.mysql, "CREATE USER ada IDENTIFIED BY /*! 'hunter2' */"),
        .init(.mysql, "CREATE USER ada IDENTIFIED BY hunter2"),
        .init(.mysql, "GRANT ALL ON *.* TO 'ada'@'%' IDENTIFIED BY 'hunter2' WITH GRANT OPTION", keeps: ["'ada'@'%'", "WITH GRANT OPTION"]),
        .init(.mysql, "SET PASSWORD FOR 'ada'@'%' = 'hunter2'", keeps: ["'ada'@'%'"]),
        .init(.mysql, "SET PASSWORD = PASSWORD('hunter2')"),
        .init(.mysql, "CHANGE MASTER TO MASTER_HOST='db', MASTER_PASSWORD='hunter2'", keeps: ["MASTER_HOST='db'"]),
        .init(.mysql, "START REPLICA USER='ada' PASSWORD='hunter2'", keeps: ["USER='ada'"]),
        .init(.mysql, "CREATE SERVER s FOREIGN DATA WRAPPER mysql OPTIONS (USER 'ada', PASSWORD 'hunter2')", keeps: ["USER 'ada'"]),
        .init(.mysql, "CLONE INSTANCE FROM 'ada'@'db':3306 IDENTIFIED BY 'hunter2'", keeps: ["'ada'@'db':3306"]),
        .init(.mysql, "PREPARE s FROM 'ALTER USER ada IDENTIFIED BY \\'hunter2\\''", keeps: ["PREPARE s FROM"]),
        .init(.mysql, "SELECT AES_DECRYPT(card, 'hunter2') FROM cards", keeps: ["FROM cards"]),
        .init(.mysql, #"UPDATE hooks SET config = "{\"password\":\"hunter2\"}""#, keeps: ["UPDATE hooks SET config"]),
        .init(.mysql, "# CREATE USER ada IDENTIFIED BY 'hunter2'\nSELECT 1", keeps: ["SELECT 1"]),
        // Redis
        .init(.redis, "AUTH hunter2", keeps: ["AUTH"]),
        .init(.redis, "auth ada hunter2", keeps: ["auth ada"]),
        .init(.redis, "\"AU\\x54H\" 'hunter2'"),
        .init(.redis, "GET a\nAUTH \"hun ter hunter2\"\nGET b", keeps: ["GET a", "GET b"]),
        .init(.redis, "SET a \"b\nAUTH hunter2", keeps: ["SET a"]),
        .init(.redis, "AUTH \"b\nhunter2\""),
        .init(.redis, "HELLO 3 AUTH ada hunter2 SETNAME x", keeps: ["HELLO 3 AUTH ada", "SETNAME x"]),
        .init(.redis, "CONFIG SET requirepass hunter2", keeps: ["CONFIG SET requirepass"]),
        .init(.redis, "CONFIG SET maxmemory 1gb masterauth hunter2", keeps: ["maxmemory 1gb"]),
        .init(.redis, "config set tls-key-file-pass \"hunter2\""),
        .init(.redis, "ACL SETUSER ada on >hunter2 ~cache:* +get", keeps: ["ACL SETUSER ada on >", "~cache:* +get"]),
        .init(.redis, "ACL SETUSER ada on \">hunter2\" #hunter2", keeps: ["ACL SETUSER ada on"]),
        .init(.redis, "MIGRATE db 6379 k 0 5000 AUTH2 ada hunter2 KEYS a", keeps: ["AUTH2 ada", "KEYS a"]),
        .init(.redis, "MIGRATE db 6379 k 0 5000 AUTH hunter2"),
        .init(.redis, "SENTINEL SET main auth-pass hunter2", keeps: ["SENTINEL SET main auth-pass"]),
        .init(.redis, "SET url redis://:hunter2@db:6379", keeps: ["SET url redis://:", "@db:6379"]),
        .init(.redis, "HSET user:1 password hunter2", keeps: ["HSET user:1 password "]),
        .init(.redis, "HSET user:1 name Ada \"smtp_password\" \"hun ter hunter2\" city Rome", keeps: ["name Ada", "city Rome"]),
        .init(.redis, "hsetnx user:1 passwordHash hunter2", keeps: ["hsetnx user:1 passwordHash "]),
        .init(.redis, "HMSET user:1 name Ada Lovelace password hunter2", keeps: ["name Ada Lovelace"]),
        .init(.redis, "HSET user:1:credentials login hunter2", keeps: ["login "]),
        .init(.redis, "HSETEX user:1 EX 60 FIELDS 1 password hunter2", keeps: ["EX 60 FIELDS 1 password "]),
        .init(.redis, "XADD logins * user ada password hunter2", keeps: ["user ada"]),
        .init(.redis, "SET smtp_password hunter2 KEEPTTL", keeps: ["SET smtp_password ", " KEEPTTL"]),
        .init(.redis, "SETEX user:1:secret 60 hunter2", keeps: ["user:1:secret 60 "]),
        .init(.redis, "MSET a 1 db.password hunter2 b 2", keeps: ["a 1 db.password ", "b 2"]),
        .init(.redis, "RPUSH app:passwords a hunter2"),
        .init(.redis, "JSON.SET user:1 $.password '\"hunter2\"'", keeps: ["user:1 $.password "]),
        .init(.redis, #"SET cfg "{\"password\":\"hunter2\",\"city\":\"Rome\"}" KEEPTTL"#, keeps: [#"\"city\":\"Rome\"}" KEEPTTL"#]),
        .init(.redis, #"SET cfg '{"password": "it\'s hunter2"}'"#),
        .init(.redis, #"SET cfg {"password": "hunter2"}"#, keeps: ["SET cfg {"]),
        .init(.redis, "SET cfg {\n  \"password\": \"hunter2\"\n}"),
        .init(.redis, "SET dsn \"host=db password=hunter2 user=ada\"", keeps: ["host=db", "user=ada\""]),
        .init(.redis, #"SET env "A=1\npass=hunter2\nB=2""#, keeps: ["A=1", "B=2"]),
        .init(.redis, "LPUSH jobs password=hunter2", keeps: ["LPUSH jobs password="]),
        // MongoDB
        .init(.mongodb, #"db.createUser({user: "ada", pwd: "hunter2", roles: ["read"]})"#, keeps: [#"user: "ada""#, #"roles: ["read"]"#]),
        .init(.mongodb, #"db.runCommand({"updateUser": "ada", "pwd": 'hunter2'})"#, keeps: [#""updateUser": "ada""#]),
        .init(.mongodb, #"db.changeUserPassword("ada", "hunter2")"#, keeps: ["db.changeUserPassword("]),
        .init(.mongodb, #"db.auth("ada", "hunter2")"#, keeps: ["db.auth("]),
        .init(.mongodb, #"db.users.find({password: {$in: ["a", "hunter2"]}, city: "Rome"})"#, keeps: [#"city: "Rome""#]),
        .init(.mongodb, #"db.users.find({password: "it\"s hunter2"})"#),
        .init(.mongodb, "{ createUser: 'ada', pwd: 'hunter2' }", keeps: ["createUser: 'ada'"]),
        // Memcached has no credentials of its own, but a value may be one.
        .init(.memcached, "set url 0 0 30\nredis://ada:hunter2@db"),
        .init(.memcached, "set password 0 0 \"hunter2\"", keeps: ["set password 0 0 "]),
        .init(.memcached, "cas user:1:password 5 60 7 99 'hunter2'\nget a", keeps: ["cas user:1:password 5 60 7 99 ", "get a"]),
        .init(.memcached, "set password 0 0 7\r\nhunter2\r\nget a", keeps: ["set password 0 0 7\r\n", "get a"]),
        .init(.memcached, "set password 0 0 9\na\nhunter2\nget a", keeps: ["get a"]),
        .init(.memcached, "set password 0 0 hunter2", keeps: ["set password 0 0 "]),
        .init(.memcached, "ms smtp_password T60 \"hunter2\"", keeps: ["ms smtp_password T60 "]),
        .init(.memcached, "ms smtp_password 7 T60\nhunter2", keeps: ["ms smtp_password 7 T60"]),
        .init(.memcached, #"set cfg 0 0 "{\"password\":\"hunter2\",\"city\":\"Rome\"}""#, keeps: [#"\"city\":\"Rome\"}""#]),
        .init(.memcached, "set cfg 0 0 40\n{\n\"password\": \"hunter2\"\n}"),
        // Unknown engine: every rule applies.
        .init(nil, "AUTH hunter2"),
        .init(nil, "ALTER USER ada PASSWORD 'hunter2'"),
        .init(nil, "db.createUser({user: \"ada\", pwd: \"hunter2\"})"),
    ]

    @Test(arguments: leaking) func removesTheSecret(_ sample: Sample) {
        let redaction = StatementRedactor.redact(sample.statement, engine: sample.engine)
        #expect(!redaction.statement.contains("hunter2"))
        #expect(redaction.statement.contains(Self.marker))
        #expect(redaction.containsSecrets)
        for text in sample.keeps { #expect(redaction.statement.contains(text), "lost \(text) in \(redaction.statement)") }
    }

    static let harmless: [Sample] = [
        .init(.postgres, "SELECT id, password FROM users WHERE city = 'Rome' AND age > 21"),
        .init(.postgres, "CREATE TABLE users (id int, password text NOT NULL, role text DEFAULT 'user')"),
        .init(.postgres, "ALTER TABLE users ALTER COLUMN password SET DEFAULT 'x'::text"),
        .init(.postgres, "ALTER ROLE ada PASSWORD NULL"),
        .init(.postgres, "CREATE ROLE ada LOGIN VALID UNTIL '2027-01-01'"),
        .init(.postgres, "INSERT INTO users (name, city) VALUES ('Ada', 'London')"),
        .init(.postgres, "SELECT 'don''t worry', $$a $ b$$, \"weird name\" -- it's fine"),
        .init(.postgres, "SELECT 'https://example.com/path?q=1', 'ada@example.com'"),
        .init(.postgres, "SELECT u.password = v.password FROM u, v"),
        .init(.mysql, "ALTER USER 'ada'@'%' PASSWORD EXPIRE"),
        .init(.mysql, "ALTER USER ada IDENTIFIED BY RANDOM PASSWORD"),
        .init(.postgres, "SELECT * FROM passwords WHERE (id = 5) AND city IN ('Rome')"),
        .init(.postgres, "GRANT SELECT ON secrets TO ada"),
        .init(.mongodb, "db.getCollection(\"secrets\").find({city: \"Rome\"})"),
        .init(.mysql, "SELECT `password` FROM `users` WHERE name LIKE \"a%\" # it's fine"),
        .init(.mysql, "SELECT 5--1, 'a\\'b'"),
        .init(.redis, "SET password-hint blue\nGET auth\nHGETALL config"),
        .init(.postgres, "INSERT INTO users (name, city) VALUES ('Ada', 'London') ON CONFLICT (name) DO UPDATE SET (name, city) = ('Ada', 'Rome')"),
        .init(.postgres, "SELECT md5(password) AS \"hash\", replace(name, 'a', 'b') FROM users WHERE (name, city) = ('Ada', 'Rome')"),
        .init(.postgres, "WITH v (id, password) AS (SELECT id, password FROM users WHERE city = 'Rome') SELECT * FROM v"),
        .init(.postgres, "UPDATE users SET (login, password) = (SELECT login, password FROM old WHERE city = 'Rome')"),
        .init(.postgres, "SELECT CASE WHEN password IS NULL THEN 'none' ELSE 'set' END FROM users"),
        .init(.postgres, "UPDATE users SET password = old.password, city = 'Rome' WHERE name = 'Ada'"),
        .init(.postgres, "GRANT INSERT (id, password) ON users TO ada"),
        .init(.mysql, "INSERT INTO t (id, city) VALUES (1, 'Rome') ON DUPLICATE KEY UPDATE password = VALUES(password), city = 'Rome'"),
        .init(.mysql, "SELECT INSERT(password, 1, 2, 'x') FROM users"),
        .init(.redis, "HSET user:1 name Ada city Rome"),
        .init(.redis, "HGET user:1 password\nGET user:password:7\nEXPIRE user:7:password 60\nHDEL user:7 password"),
        .init(.redis, "SET {user:7}:name Ada\nSET cfg \"{\\\"city\\\":\\\"Rome\\\"}\"\nSET note \"her password is safe\""),
        .init(.memcached, "set password-hint 0 0 \"blue\"\ntouch password 60\ndelete password\nset a 0 0 4\nblue"),
        .init(.redis, "CONFIG GET requirepass"),
        .init(.redis, "CONFIG SET maxmemory 1gb"),
        .init(.redis, "ACL LIST"),
        .init(.redis, "AUTH"),
        .init(.memcached, "get password"),
        .init(.mongodb, "db.users.find({age: {$gt: 21}}, {name: 1}).sort({_id: -1})"),
        .init(.mongodb, "db.users.countDocuments({name: /o'brien/i})"),
        .init(.postgres, ""),
        .init(nil, "SELECT 1"),
    ]

    @Test(arguments: harmless) func leavesOtherStatementsAlone(_ sample: Sample) {
        let redaction = StatementRedactor.redact(sample.statement, error: "syntax error at \"x\"", engine: sample.engine)
        #expect(redaction.statement == sample.statement)
        #expect(redaction.error == "syntax error at \"x\"")
        #expect(!redaction.containsSecrets)
    }

    @Test(arguments: [
        "syntax error at or near \"hunter2\"",
        "You have an error in your SQL syntax; check the manual for the right syntax to use near 'PASSWORD hun' at line 1",
        "erreur de syntaxe sur ou près de « hunter2 »",
        "unexpected value hunter2 in statement",
    ])
    func removesTheSecretFromTheError(_ message: String) throws {
        let error = try #require(StatementRedactor.redact("ALTER USER ada PASSWORD hunter2", error: message, engine: .postgres).error)
        #expect(!error.contains("hun"))
        #expect(error.contains(Self.marker))
        #expect(error.hasPrefix(String(message.prefix(10))))
    }

    @Test(arguments: [
        Sample(.postgres, "EXPLAIN ANALYZE INSERT INTO users (id, password) VALUES (1, 'hunter2')"), .init(.postgres, "UPDATE users SET (login, password) = ('ada', 'hunter2')"),
        .init(.mysql, "UPDATE users SET password = CASE WHEN true THEN 'hunter2' END"), .init(.redis, "HSET user:1 password hunter2"),
        .init(.redis, #"SET cfg "{\"password\":\"hunter2\"}""#), .init(.memcached, "set password 0 0 \"hunter2\""),
    ])
    func removesWhatAColumnOrAKeyAnnouncesFromTheErrorToo(_ sample: Sample) {
        #expect(StatementRedactor.redact(sample.statement, error: "bad value hunter2", engine: sample.engine).error == "bad value \(Self.marker)")
    }

    @Test func errorsMatchTheDecodedSecretToo() throws {
        let redaction = StatementRedactor.redact("ALTER USER ada PASSWORD 'it''s'", error: "password it's is too short", engine: .postgres)
        #expect(redaction.error?.contains("it") == false)
    }

    /// Each of these secrets also appears in the marker, so replacing one at a time would grow the message without end.
    @Test func secretsThatLookLikeTheMarkerDoNotMultiply() throws {
        let values = "redacts <>".map { "('\($0)')" }.joined(separator: ", ")
        let redaction = StatementRedactor.redact("INSERT INTO t (password) VALUES \(values)", error: "bad red \(StatementRedactor.marker)", engine: .postgres)
        #expect(try #require(redaction.error).count < 1_000)
    }

    @Test func bulkInsertsLoseTheErrorMessage() {
        let values = (0..<5_000).map { "('s\($0)')" }.joined(separator: ", ")
        let redaction = StatementRedactor.redact("INSERT INTO t (password) VALUES \(values)", error: "duplicate key s1234", engine: .postgres)
        #expect(redaction.error == Self.marker)
        #expect(!redaction.statement.contains("s1234"))
    }

    /// Long input of every shape that could make a careless scanner quadratic or recursive without limit.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "password(", "'password' ", "password=", "'password=", "/*", "/*!", "$a$ $", "$a", "://", "://a:b@", "'", "\"", "\\'", "''", "$$ '", "IDENTIFIED BY '",
        "INSERT INTO t (password) VALUES (", "AUTH \"", "`", "{\"pwd\":[", ";", "'\"`", "insert ", "insert into t (", "(password) = (", "(values ",
        "(values (1)) v (password) ", "password = case ", "password = a.", "(a,", "partition (a) ", "hset a password ", "set password 0 0 9\n", "a=b ", "{\"", "[ ",
        "[", "'''", "r'''", "''''", "pragma key ", "attach a key ", "?token=", "://a?token=b&", "eyJ", "eyJ.", "-----BEGIN ", "-----BEGIN PRIVATE KEY-----", "-----END ",
    ])
    func survivesHostileInput(_ piece: String) {
        let text = String(repeating: piece, count: 100_000 / piece.utf8.count)
        for engine in Engine.allCases.map(Optional.some) + [nil] { _ = StatementRedactor.redact(text, engine: engine) }
        let nested = (0..<12).reduce("ALTER USER a PASSWORD 'hunter2'") { text, _ in "SELECT '\(text.replacing("'", with: "''"))'" }
        #expect(!StatementRedactor.redact(nested, engine: .postgres).statement.contains("hunter2"))
    }

    /// The names of connections that do not exist, as a requester wrote them.
    @Test(arguments: [
        "app:hunter2@db.example.com/shop", "postgres://app:hunter2@db.example.com/shop", "host=db user=app password = hunter2", "host=db password='hun ter hunter2'",
        "Server=db;Password=hunter2", #"{"password": "hunter2"}"#, "app:hun@ter@hunter2@db",
    ])
    func connectionNamesHaveNoPassword(_ name: String) throws {
        let redaction = StatementRedactor.redact(connectionName: name, error: "No connection named “\(name)” is available.")
        #expect(!redaction.statement.contains("hunter2") && redaction.statement.contains(Self.marker))
        #expect(try #require(redaction.error).contains("hunter2") == false)
        #expect(StatementRedactor.redact(connectionName: "Shop: EU / main", error: "x").statement == "Shop: EU / main")
    }

    @Test func keepsTextAroundSecretsIntact() {
        let redaction = StatementRedactor.redact("SELECT 'ñandú 🦤'; ALTER USER ñu PASSWORD '🔑clé'; SELECT 'fin ✅'", engine: .postgres)
        #expect(redaction.statement == "SELECT 'ñandú 🦤'; ALTER USER ñu PASSWORD \(Self.marker); SELECT 'fin ✅'")
    }
}
