import DBCore
import DBPolicy
import Testing

/// What the app shows and asks before running something with write access (QRY-5, APR-4).
@Suite struct ClassificationTests {
    struct Expectation: Sendable, CustomTestStringConvertible {
        let engine: Engine, text: String, kind: StatementKind, isDestructive: Bool
        init(_ engine: Engine, _ text: String, _ kind: StatementKind, destructive: Bool = false) {
            self.engine = engine
            self.text = text
            self.kind = kind
            isDestructive = destructive
        }
        var testDescription: String { "\(engine.rawValue): \(text)" }
    }

    @Test(arguments: [
        .init(.postgres, "SELECT 1", .read),
        .init(.postgres, "SELECT * FROM t FOR UPDATE", .write),
        .init(.postgres, "SELECT nextval('s')", .write),
        .init(.postgres, "SELECT pg_sleep(1)", .read),
        .init(.postgres, "SELECT pg_terminate_backend(1)", .administration),
        .init(.postgres, "SELECT query_to_xml('delete from t', true, true, '')", .unknown),
        .init(.postgres, "SELECT * INTO x FROM t", .schemaChange),
        .init(.postgres, "INSERT INTO t (a) VALUES (1) ON CONFLICT (a) DO UPDATE SET a = 2", .write),
        .init(.postgres, "INSERT INTO t WITH x AS (SELECT 1) SELECT * FROM x", .write),
        .init(.postgres, "UPDATE t SET a = 1 WHERE id = 1", .write),
        .init(.postgres, "UPDATE t SET a = 1", .write, destructive: true),
        .init(.postgres, "UPDATE t SET a = (SELECT b FROM u WHERE u.id = 1)", .write, destructive: true),
        .init(.postgres, "UPDATE t SET a = 1 FROM u WHERE u.id = t.id RETURNING *", .write),
        .init(.postgres, "UPDATE t SET \"where\" = 1", .write, destructive: true),
        .init(.postgres, "UPDATE t SET a = 1 -- WHERE id = 1", .write, destructive: true),
        .init(.postgres, "UPDATE t SET a = ' WHERE id = 1'", .write, destructive: true),
        .init(.postgres, "DELETE FROM t WHERE id = 1", .write),
        .init(.postgres, "DELETE FROM t", .write, destructive: true),
        .init(.postgres, "DELETE FROM t USING (SELECT 1 WHERE true) x", .write, destructive: true),
        .init(.postgres, "DELETE FROM t WHERE true", .write, destructive: true),
        .init(.postgres, "DELETE FROM t WHERE ((1 = 1)) RETURNING *", .write, destructive: true),
        .init(.postgres, "DELETE FROM t WHERE id = 5 OR 1=1", .write, destructive: true),
        .init(.postgres, "DELETE FROM t WHERE id = id", .write, destructive: true),
        .init(.postgres, "DELETE FROM t WHERE 1 = 1 AND id = 5", .write),
        .init(.postgres, "DELETE FROM t WHERE false", .write),
        .init(.postgres, "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", .write, destructive: true),
        .init(.postgres, "WITH d AS (DELETE FROM t WHERE id = 1 RETURNING *) INSERT INTO log SELECT * FROM d", .write),
        .init(.postgres, "MERGE INTO t USING s ON t.id = s.id WHEN NOT MATCHED THEN INSERT (a) VALUES (1)", .write),
        .init(.postgres, "TRUNCATE t", .write, destructive: true),
        .init(.postgres, "DROP INDEX i", .schemaChange, destructive: true),
        .init(.postgres, "CREATE TABLE IF NOT EXISTS t (id int DEFAULT nextval('s'))", .schemaChange),
        .init(.postgres, "CREATE OR REPLACE VIEW v AS SELECT 1", .schemaChange),
        .init(.postgres, "CREATE FUNCTION f() RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT 1; END", .schemaChange),
        .init(.postgres, "ALTER TABLE t ADD COLUMN c int", .schemaChange),
        .init(.postgres, "ALTER TABLE t DROP COLUMN c", .schemaChange, destructive: true),
        .init(.postgres, "ALTER TABLE t DROP c", .schemaChange, destructive: true),
        .init(.postgres, "ALTER TABLE t ALTER c DROP NOT NULL, DROP CONSTRAINT x", .schemaChange),
        .init(.postgres, "CREATE USER bob PASSWORD 'hunter2'", .administration),
        .init(.postgres, "ALTER SYSTEM SET x = 1", .administration),
        .init(.postgres, "GRANT ALL ON t TO bob", .administration),
        .init(.postgres, "SET search_path = x", .administration),
        .init(.postgres, "BEGIN; UPDATE t SET a = 1 WHERE id = 1; COMMIT", .administration),
        .init(.postgres, "SELECT 1; DELETE FROM t WHERE id = 1", .write),
        .init(.postgres, "DO $$ BEGIN END $$", .unknown),
        .init(.postgres, "EXPLAIN DELETE FROM t", .read),
        .init(.postgres, "EXPLAIN ANALYZE DELETE FROM t", .write, destructive: true),
        .init(.postgres, "COPY t TO PROGRAM 'x'", .administration),
        .init(.postgres, "nonsense", .unknown),
        .init(.mysql, "REPLACE INTO t VALUES (1)", .write),
        .init(.mysql, "INSERT INTO t (a) VALUES (1) ON DUPLICATE KEY UPDATE a = VALUES(a)", .write),
        .init(.mysql, "DELETE FROM t LIMIT 5", .write, destructive: true),
        .init(.mysql, "DELETE FROM t WHERE 0 || 1", .write, destructive: true),
        .init(.mysql, "CREATE OR REPLACE TABLE t (id int)", .schemaChange, destructive: true),
        .init(.mysql, "ALTER TABLE t TRUNCATE PARTITION p", .schemaChange, destructive: true),
        .init(.mysql, "ALTER TABLE t DROP INDEX i", .schemaChange),
        .init(.mysql, "DROP USER bob", .administration, destructive: true),
        .init(.mysql, "RESET MASTER", .administration, destructive: true),
        .init(.mysql, "DELIMITER //\nCREATE PROCEDURE p()\nBEGIN\n  DELETE FROM t;\nEND//\nDELIMITER ;", .schemaChange),
        .init(.mysql, "DELIMITER //\nCREATE TABLE t (id int); DROP DATABASE d//", .unknown),
        .init(.mysql, "DELIMITER //\nSELECT 1; DROP DATABASE d//", .unknown),
        .init(.mysql, "SELECT 1 /*!50000 + 1 */", .unknown),
        .init(.redis, "GET a", .read),
        .init(.redis, "SET a 1", .write),
        .init(.redis, "FLUSHALL", .write, destructive: true),
        .init(.redis, "CONFIG SET a b", .administration),
        .init(.redis, "SHUTDOWN", .administration, destructive: true),
        .init(.redis, "EVAL x 0", .unknown),
        .init(.redis, "GET a\nFLUSHDB\nGET b", .write, destructive: true),
        .init(.memcached, "get a", .read),
        .init(.memcached, "delete a", .write),
        .init(.memcached, "flush_all", .write, destructive: true),
        .init(.memcached, "nonsense", .unknown),
        .init(.mongodb, "db.a.find()", .read),
        .init(.mongodb, "db.a.deleteOne({})", .write),
        .init(.mongodb, "db.a.deleteMany({})", .write, destructive: true),
        .init(.mongodb, "db.a.deleteMany({x: 1})", .write),
        .init(.mongodb, "db.a.updateMany({}, {$set: {a: 1}})", .write, destructive: true),
        .init(.mongodb, "db.a.updateOne({}, {$set: {a: 1}})", .write),
        .init(.mongodb, "db.a.aggregate([{$out: 'b'}])", .write, destructive: true),
        .init(.mongodb, "{drop: 'a'}", .schemaChange, destructive: true),
        .init(.mongodb, "{renameCollection: 'a.b', to: 'a.c', dropTarget: true}", .schemaChange, destructive: true),
        .init(.mongodb, "{renameCollection: 'a.b', to: 'a.c'}", .schemaChange),
        .init(.mongodb, "db.a.find({$where: 'x'})", .unknown),
    ] as [Expectation])
    func classifies(_ expected: Expectation) {
        let result = assess(expected.text, expected.engine)
        #expect(result.kind == expected.kind, "\(result.readOnlyViolations)")
        #expect(result.isDestructive == expected.isDestructive)
        // The user always sees why.
        if expected.isDestructive { #expect(result.warnings.first?.severity == .danger) }
        if expected.kind != .read { #expect(!result.readOnlyViolations.isEmpty) }
    }

    private func messages(_ text: String, _ engine: Engine = .postgres) -> [String] { assess(text, engine).warnings.map(\.message) }

    @Test func warnsInPlainEnglish() {
        #expect(messages("DELETE FROM t") == ["Deletes every row: there is no WHERE."])
        #expect(messages("UPDATE t SET a = 1 WHERE true") == ["Updates every row: the WHERE is always true."])
        #expect(messages("INSERT INTO t (a) VALUES (nextval('s'), lower('A'))") == ["Inserts rows."])
        #expect(messages("INSERT IGNORE s.t (a) SELECT upper(b) FROM u", .mysql) == ["Inserts rows."])
        #expect(messages("SELECT 1; SELECT 2; SELECT 3") == ["Contains 3 statements."])
        #expect(messages("SELECT 1; DROP TABLE t") == ["Drops database objects and their data.", "Contains 2 statements."])
        #expect(messages("EXPLAIN ANALYZE SELECT 1") == ["EXPLAIN ANALYZE runs the statement."])
        #expect(messages("EXPLAIN DELETE FROM t") == [])
        #expect(messages("SELECT 1") == [])
        #expect(messages("CREATE TABLE t (id int)") == ["Creates database objects."])
    }

    @Test func countsStatements() {
        #expect(assess("SELECT 1; SELECT 2;", .postgres).statementCount == 2)
        #expect(assess("", .postgres).statementCount == 0)
        #expect(assess("GET a\n\nGET b", .redis).statementCount == 2)
        #expect(assess("db.a.find(); db.b.find({", .mongodb).statementCount == 2)
    }

    @Test func namesUnknownFunctions() {
        func warning(_ text: String, _ engine: Engine = .postgres) -> String? {
            let result = assess(text, engine)
            #expect(result.isAllowedReadOnly, "\(result.readOnlyViolations)")
            return result.warnings.first { $0.severity == .caution }?.message
        }
        #expect(warning("SELECT my_func(1), other(2), my_func(3)") == "Calls functions with unknown effects: my_func(), other().")
        #expect(warning("SELECT app.do_it(1)") == "Calls functions with unknown effects: app.do_it().")
        // A user function can have the name of a built-in one in another schema.
        #expect(warning("SELECT public.lower('a')") == "Calls functions with unknown effects: public.lower().")
        #expect(warning("SELECT \"LOWER\"('a')") == "Calls functions with unknown effects: LOWER().")
        #expect(warning("SELECT pg_catalog.lower('a')") == nil)
        #expect(warning("SELECT db.lower('a')", .mysql) == "Calls functions with unknown effects: db.lower().")
        #expect(warning("SELECT DISTINCT ON (a) my_func(b) FROM t")?.contains("my_func") == true)
        #expect(warning("SELECT a OPERATOR(pg_catalog.+) my_func(b) FROM t")?.contains("my_func") == true)
        #expect(warning("SELECT f1(), f2(), f3(), f4(), f5(), f6(), f7()") == "Calls functions with unknown effects: f1(), f2(), f3(), f4(), f5() and more.")
        #expect(assess("UPDATE t SET a = my_func(b) WHERE id = 1", .postgres).warnings.contains { $0.message.contains("my_func()") })
    }

    /// The text does not say whether `.city` is a field or a function, so it is not a caution.
    @Test func namesPossibleFunctionsReachedWithADot() {
        #expect(messages("SELECT (address).city, (a).zip, (a).city, (a).lower FROM t") == ["Reads fields, or calls functions with these names: .city, .zip."])
        #expect(messages("SELECT t.city, s.t.zip FROM s.t") == [])
        let fields = (0..<50).map { "(a).f\($0)" }.joined(separator: ", ")
        #expect(assess("WITH x AS (SELECT \(fields)) DELETE FROM t", .postgres).warnings.map(\.severity) == [.danger, .info])
    }

    @Test func allowsUserVariablesButNamesTheirEffect() {
        let result = assess("SELECT @n := @n + 1 FROM t", .mysql)
        #expect(result.isAllowedReadOnly)
        #expect(result.warnings.map(\.severity) == [.info])
        #expect(assess("UPDATE t SET a = (@n := @n + 1) WHERE id > 0", .mysql).kind == .write)
    }

    @Test func hostileNamesAreSafeToShow() {
        let long = String(repeating: "a", count: 5_000)
        for text in ["SELECT \"x\u{202E}\u{200B}y\"(1)", "SELECT \"a\nb\"(1)", "SELECT \(long)(1)", "SELECT \"\u{3164}\"(1)"] {
            for message in assess(text, .postgres).warnings.map(\.message) {
                #expect(message.count < 200)
                #expect(!message.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint || $0.properties.isBidiControl || $0 == "\n" })
            }
        }
    }

    @Test func neverShowsValues() {
        for text in ["CREATE USER bob PASSWORD 'hunter2'", "ALTER ROLE bob PASSWORD 'hunter2'", "SELECT dblink('password=hunter2')",
                     "SELECT 'hunter2", "SET x = 'hunter2'", "SELECT 'hunter2\\'"] {
            #expect(!"\(assess(text, .postgres))".contains("hunter2"))
        }
        #expect(!"\(assess("{createUser: 'bob', pwd: 'hunter2'}", .mongodb))".contains("hunter2"))
        #expect(!"\(assess("{createUser: 'bob', pwd: 'hunter2", .mongodb))".contains("hunter2"))
    }
}
