import DBCore
@testable import DBStore
import Foundation
import Testing

/// SQLite, D1, Turso and BigQuery.
@Suite struct NewDialectRedactorTests {
    typealias Sample = StatementRedactorTests.Sample
    private static let marker = StatementRedactor.marker

    /// Every sample hides the word `hunter2`.
    static let leaking: [Sample] = [
        // The key of an encrypted file.
        .init(.sqlite, "PRAGMA key = 'hunter2'", keeps: ["PRAGMA key = "]),
        .init(.sqlite, "PRAGMA main.rekey('hunter2'); SELECT 'kept'", keeps: ["PRAGMA main.rekey(", "SELECT 'kept'"]),
        .init(.sqlite, "pragma \"key\" = \"x'hunter2'\"", keeps: ["pragma \"key\" = "]),
        .init(.sqlite, "PRAGMA key=hunter2"),
        .init(.sqlite, "PRAGMA hexkey('hunter2')"),
        .init(.sqlite, "PRAGMA [textrekey] = hunter2"),
        .init(.sqlite, "EXPLAIN PRAGMA key = 'hunter2'"),
        .init(.sqlite, "ATTACH DATABASE 'x.db' AS other KEY 'hunter2'", keeps: ["ATTACH DATABASE 'x.db' AS other KEY "]),
        .init(.sqlite, "attach 'x.db' as other key \"hunter2\"", keeps: ["'x.db'"]),
        // Every form of name and of text.
        .init(.sqlite, "UPDATE users SET [password] = 'hunter2' WHERE id = 7", keeps: ["WHERE id = 7"]),
        .init(.sqlite, "UPDATE users SET `password` = 'hunter2', city = 'Rome'", keeps: ["city = 'Rome'"]),
        .init(.sqlite, "SELECT 1 FROM users WHERE password = \"hunter2\" AND city = 'Rome'", keeps: ["'Rome'"]),
        .init(.sqlite, "SELECT 1 FROM users WHERE password LIKE \"hunter2\""),
        .init(.sqlite, "INSERT OR REPLACE INTO users (\"name\", [password]) VALUES ('Ada', 'hunter2'), ('Bob', \"xhunter2\")", keeps: ["'Ada'", "'Bob'"]),
        .init(.sqlite, "INSERT INTO [users] ([my password], city) VALUES ('hunter2', 'Rome')", keeps: ["'Rome'"]),
        .init(.sqlite, "UPDATE users SET password = 'a\\' || 'hunter2'"),
        .init(.sqlite, "UPDATE users SET password = 'it''s hunter2'"),
        .init(.sqlite, "UPDATE hooks SET config = json_set(config, '$.api_key', 'hunter2')"),
        .init(.sqlite, "SELECT 1 -- libsql://db-ada.turso.io?authToken=hunter2", keeps: ["libsql://db-ada.turso.io?authToken="]),
        .init(.sqlite, "SELECT 'libsql://db-ada.turso.io?tls=1&authToken=hunter2&x=1'", keeps: ["?tls=1&authToken="]),
        // BigQuery.
        .init(.bigquery, "UPDATE d.users SET password = '''it's hunter2''' WHERE id = 7", keeps: ["WHERE id = 7"]),
        .init(.bigquery, #"UPDATE d.users SET password = r"\hunter2", city = 'Rome'"#, keeps: ["city = 'Rome'"]),
        .init(.bigquery, #"UPDATE d.users SET password = "a\"hunter2" WHERE id = 7"#, keeps: ["WHERE id = 7"]),
        .init(.bigquery, "UPDATE d.users SET password = b'hunter2'"),
        .init(.bigquery, "UPDATE d.users SET password = 'a' 'hunter2'"),
        .init(.bigquery, "INSERT INTO `p-1.d.users` (`name`, `password`) VALUES ('Ada', \"\"\"hunter2\"\"\")", keeps: ["'Ada'", "`p-1.d.users`"]),
        .init(.bigquery, "SELECT AEAD.DECRYPT_STRING(KEYS.KEYSET_FROM_JSON('hunter2'), card, '') FROM d.cards", keeps: ["FROM d.cards"]),
        .init(.bigquery, "SELECT KEYS.ADD_KEY_FROM_RAW_BYTES(b'', 'AES_CBC_PKCS', b'hunter2')"),
        .init(.bigquery, "SELECT DETERMINISTIC_ENCRYPT(FROM_BASE64('hunter2'), a, b) FROM t", keeps: ["FROM t"]),
        .init(.bigquery, "DECLARE api_key STRING DEFAULT 'hunter2'"),
        .init(.bigquery, "SET password = 'hunter2'"),
        .init(.bigquery, "SELECT 1 --password='hunter2'"),
        .init(.bigquery, "# password='hunter2'\nSELECT 'kept'", keeps: ["SELECT 'kept'"]),
        .init(.bigquery, "SELECT * FROM EXTERNAL_QUERY('c', '''ALTER USER ada PASSWORD 'hunter2' ''')", keeps: ["ALTER USER ada PASSWORD"]),
        .init(.bigquery, #"SELECT '{"private_key": "hunter2", "project_id": "p"}'"#, keeps: [#""project_id": "p""#]),
        .init(.bigquery, "jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=p;OAuthPvtKey=hunter2;Location=EU", keeps: ["ProjectId=p", "Location=EU"]),
        .init(nil, "PRAGMA key = 'hunter2'"),
        .init(nil, "SELECT password = '''hunter2'''"),
    ]

    @Test(arguments: leaking) func removesTheSecret(_ sample: Sample) {
        let redaction = StatementRedactor.redact(sample.statement, error: "near hunter2", engine: sample.engine)
        #expect(!redaction.statement.contains("hunter2") && redaction.statement.contains(Self.marker) && redaction.containsSecrets, "\(redaction.statement)")
        for text in sample.keeps { #expect(redaction.statement.contains(text), "lost \(text) in \(redaction.statement)") }
    }

    @Test(arguments: [
        Sample(.sqlite, "SELECT id, [password] FROM users WHERE city = 'Rome'"), .init(.sqlite, "PRAGMA table_info(users)"), .init(.sqlite, "PRAGMA user_version = 5"), .init(.sqlite, "ATTACH 'x.db' AS other"),
        .init(.sqlite, "CREATE TABLE users (id INTEGER PRIMARY KEY, password TEXT NOT NULL)"), .init(.sqlite, "SELECT 'it''s', \"weird name\", [a;b], `c`, x'00ff' -- it's fine"), .init(.sqlite, "SELECT key FROM settings WHERE key = 'theme'"),
        .init(.sqlite, "SELECT 'https://example.com/path?page=1&sort=name'"), .init(.bigquery, "SELECT password FROM `p-1.d.users` WHERE city = '''Rome''' # it's fine"), .init(.bigquery, "SELECT r'\\d+', b'\\x00', \"a\\\"b\", '''a 'b' c''', 5--1\n"),
        .init(.bigquery, "SELECT TO_JSON_STRING(t), 'eyJhIjoxfQ' FROM t"), .init(.bigquery, "SELECT * FROM `cfut_table`, `ya29.short`"), .init(.bigquery, "DECLARE city STRING DEFAULT 'Rome'"), .init(.bigquery, "FROM d.t |> WHERE token = 'x' |> LIMIT 5"),
    ])
    func leavesOtherStatementsAlone(_ sample: Sample) {
        let redaction = StatementRedactor.redact(sample.statement, error: "no such table: x", engine: sample.engine)
        #expect(redaction.statement == sample.statement && redaction.error == "no such table: x" && !redaction.containsSecrets, "\(redaction.statement)")
    }

    // MARK: Credentials by their shape

    private static let jwt = "eyJhbGciOiJFZERTQSJ9.eyJhIjoicnciLCJpYXQiOjF9.c2lnbmF0dXJlLW9mLXRoaXMtdG9rZW4"
    private static let key = "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkq\n-----END PRIVATE KEY-----"

    /// A token says what it is, whatever is around it.
    @Test(arguments: [jwt, "cfut_FAKEfakeFAKEfakeFAKEfakeFAKEfakeFAKEfake00000000", "cfat_FAKEfakeFAKEfakeFAKEfakeFAKE", "cfk_FAKEfakeFAKEfakeFAKEfakeFAKE", "ya29.a0AfFAKEfakeFAKEfake-FAKE_fake", "GOCSPX-FAKEfakeFAKEfakeFAKE", key, key.replacing("\n", with: "\\n"), "-----BEGIN RSA PRIVATE KEY-----\nMIIE"])
    func removesACredentialAnywhere(_ secret: String) throws {
        for template in ["%", "TURSO_AUTH_TOKEN=%", "SELECT '%'", "SELECT 1 -- %", "Authorization: Bearer %", "export CLOUDFLARE_D1_TOKEN=\"%\"\n", "INSERT INTO t VALUES (1, '%')"] {
            for engine in [Engine.sqlite, .bigquery, .postgres, .redis, .mongodb, nil] {
                let redaction = StatementRedactor.redact(template.replacing("%", with: secret), error: "near \(secret)", engine: engine)
                #expect(!redaction.statement.contains(secret.suffix(12)) && redaction.containsSecrets, "\(redaction.statement)")
                #expect(try #require(redaction.error).contains(secret.suffix(12)) == false)
            }
        }
        #expect(!StatementRedactor.redact(connectionName: "libsql://db.turso.io?authToken=\(secret)", error: nil).statement.contains(secret.suffix(12)))
        #expect(!StatementRedactor.redact(connectionName: secret, error: nil).statement.contains(secret.suffix(12)))
    }

    @Test func keepsTheRestOfAURL() {
        let redaction = StatementRedactor.redact("SELECT 'https://s3.example.com/a?X-Amz-Date=1&X-Amz-Signature=hunter2&token=hunter2&page=2'", engine: .sqlite)
        #expect(redaction.statement == "SELECT 'https://s3.example.com/a?X-Amz-Date=1&X-Amz-Signature=\(Self.marker)&token=\(Self.marker)&page=2'")
    }
}
