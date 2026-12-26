import DBCore
import DBPolicy
import Testing

/// Which permission of the CLI mode each statement needs (D3). `update` is only for what deletes nothing for sure.
@Suite struct ActionTests {
    struct Group: Sendable, CustomTestStringConvertible {
        let engine: Engine, action: AgentAction, texts: [String]
        var testDescription: String { "\(engine) \(action)" }
        init(_ engine: Engine, _ action: AgentAction, _ texts: [String]) { (self.engine, self.action, self.texts) = (engine, action, texts) }
    }

    private static let groups = [
        Group(.postgres, .read, ["SELECT * FROM t", "WITH a AS (SELECT 1) SELECT * FROM a", "SHOW search_path", "SELECT wipe()", "SELECT (r).total FROM r"]),
        Group(.postgres, .update, [
            "INSERT INTO t (a) VALUES (1)", "INSERT INTO t VALUES (nextval('s'))", "INSERT INTO t VALUES (1) ON CONFLICT (a) DO UPDATE SET a = excluded.a", "UPDATE t SET a = 1 WHERE b = 2",
            "WITH a AS (UPDATE t SET a = 1 WHERE b = 2 RETURNING *) SELECT * FROM a", "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN UPDATE SET a = 1",
            "SELECT * FROM t FOR UPDATE", "SELECT * INTO copy FROM t", "SELECT nextval('s')", "SELECT 1; SELECT 2",
            "CREATE TABLE t (id int REFERENCES u ON DELETE CASCADE, name varchar(20))", "CREATE TABLE a AS SELECT count(*) FROM t", "CREATE UNIQUE INDEX CONCURRENTLY i ON t (a)",
            "CREATE OR REPLACE VIEW v AS SELECT a FROM t", "ALTER TABLE t ADD COLUMN a int", "ALTER TABLE t RENAME TO u", "ALTER TABLE t DROP CONSTRAINT c",
            "COMMENT ON TABLE t IS 'x'", "REFRESH MATERIALIZED VIEW v", "VACUUM t",
        ]),
        Group(.postgres, .delete, [
            "DELETE FROM t WHERE id = 1", "DELETE FROM t", "TRUNCATE t", "DROP TABLE t", "UPDATE t SET a = 1", "UPDATE t SET a = 1 WHERE true",
            "WITH a AS (DELETE FROM t WHERE b = 2 RETURNING *) SELECT * FROM a", "INSERT INTO t SELECT 1; DELETE FROM t WHERE id = 1",
            "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE", "ALTER TABLE t DROP COLUMN a", "ALTER TABLE t DETACH PARTITION p", "ALTER TABLE t ALTER a TYPE int USING wipe(a)",
            // Code that nobody sees when it runs.
            "UPDATE t SET a = wipe(a) WHERE b = 2", "INSERT INTO t SELECT (r).wipe FROM r", "SELECT 1; SELECT wipe()", "CREATE TABLE a AS SELECT wipe()", "CREATE VIEW v AS SELECT wipe()",
            "CREATE TABLE a AS WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", "CREATE TABLE a AS EXECUTE wipe",
            "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'DELETE FROM t RETURNING 1'", "CREATE TRIGGER g AFTER UPDATE ON t EXECUTE FUNCTION wipe()", "CREATE RULE r AS ON UPDATE TO t DO DELETE FROM u",
            "CREATE SCHEMA s CREATE TRIGGER g AFTER UPDATE ON t EXECUTE FUNCTION wipe()", "DO $$ BEGIN DELETE FROM t; END $$", "CALL wipe()", "EXECUTE wipe", "PREPARE p AS DELETE FROM t",
            // More than data, or nobody knows what.
            "GRANT ALL ON t TO ana", "SET search_path = x", "SELECT pg_terminate_backend(1)", "SELECT lo_unlink(1)", "COPY (DELETE FROM t RETURNING *) TO STDOUT", "nonsense", "SELECT 'open",
        ]),
        Group(.mysql, .read, ["SELECT * FROM t", "SHOW TABLES"]),
        Group(.mysql, .update, ["INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = 1", "UPDATE t SET a = 1 WHERE b = 2 LIMIT 1", "RENAME TABLE a TO b",
                                "CREATE TABLE t (a timestamp ON UPDATE CURRENT_TIMESTAMP) ENGINE=InnoDB"]),
        Group(.mysql, .delete, ["REPLACE INTO t VALUES (1)", "DELETE a FROM a JOIN b ON a.id = b.id WHERE b.x = 1", "ALTER TABLE t TRUNCATE PARTITION p", "ALTER TABLE t DISCARD TABLESPACE",
                                "ALTER TABLE t ENGINE = BLACKHOLE", "CREATE DEFINER = root EVENT e ON SCHEDULE EVERY 1 DAY DO DELETE FROM t", "LOAD DATA INFILE 'x' REPLACE INTO TABLE t",
                                "UPDATE t SET a = 1 WHERE b = 2 /*! OR 1 */"]),
        Group(.sqlite, .update, ["INSERT INTO t VALUES (1)", "INSERT OR IGNORE INTO t VALUES (1)", "UPDATE t SET a = 1 WHERE b = 2"]),
        Group(.sqlite, .delete, ["INSERT OR REPLACE INTO t VALUES (1)", "REPLACE INTO t VALUES (1)", "UPDATE OR REPLACE t SET a = 1 WHERE b = 2", "ATTACH 'x' AS y", "PRAGMA writable_schema = 1",
                                 "CREATE TABLE t (a UNIQUE ON CONFLICT REPLACE)", "CREATE VIRTUAL TABLE t USING fts5(a)", "CREATE TEMP TRIGGER g AFTER UPDATE ON t BEGIN DELETE FROM u; END"]),
        Group(.bigquery, .update, ["INSERT INTO d.t (a) VALUES (1)", "UPDATE d.t SET a = 1 WHERE b = 2"]),
        Group(.bigquery, .delete, ["DELETE FROM d.t WHERE a = 1", "CREATE TABLE d.t (a INT64) OPTIONS (expiration_timestamp = TIMESTAMP '2020-01-01')", "EXPORT DATA OPTIONS (uri = 'gs://x') AS SELECT 1",
                                   "MERGE d.t USING d.s ON FALSE WHEN NOT MATCHED BY SOURCE THEN DELETE"]),
        Group(.redis, .read, ["GET a", "SCAN 0"]),
        Group(.redis, .update, ["SET a 1", "HSET a b 1", "INCR a", "LPUSH a 1", "XADD a * b 1", "SADD a 1"]),
        Group(.redis, .delete, ["DEL a", "UNLINK a", "GETDEL a", "HDEL a b", "EXPIRE a 0", "LPOP a", "LTRIM a 0 1", "SREM a 1", "XADD a MAXLEN 1 * b 1", "XADD a NOMKSTREAM maxlen 1 * b 1", "RENAME a b", "FLUSHALL",
                                "EVAL 'return 1' 0", "CONFIG SET a b", "NONSENSE a", "SET a 1\nDEL a"]),
        Group(.memcached, .update, ["incr a 1"]),
        Group(.memcached, .delete, ["delete a", "touch a -1", "gat 0 a", "flush_all"]),
        Group(.mongodb, .read, ["db.users.find({})"]),
        Group(.mongodb, .update, ["db.users.insertOne({a: 1})", "db.users.updateOne({a: 1}, {$set: {b: 2}})", "db.users.updateMany({a: 1}, {$set: {b: 2}})", #"{"findAndModify": "users", "query": {"a": 1}, "update": {"a": 2}}"#,
                                  #"{"createIndexes": "users", "indexes": [{"key": {"a": 1}, "name": "a"}]}"#, #"db.users.aggregate([{$merge: "copy"}])"#]),
        Group(.mongodb, .delete, ["db.users.deleteOne({a: 1})", "db.users.deleteMany({})", "db.users.updateMany({}, {$set: {b: 2}})", #"{"findAndModify": "users", "query": {"a": 1}, "remove": true}"#,
                                  #"{"createIndexes": "users", "indexes": [{"key": {"a": 1}, "name": "a", "expireAfterSeconds": 1}]}"#, #"{"collMod": "users"}"#, #"db.users.aggregate([{$out: "copy"}])"#,
                                  #"{"drop": "users"}"#, #"{"bulkWrite": 1, "ops": [{"delete": 0, "filter": {}}]}"#]),
    ]

    @Test(arguments: groups) func eachStatementNeedsItsPermission(_ group: Group) {
        for text in group.texts {
            let result = assess(text, group.engine)
            #expect(result.action == group.action, "\(text): \(result)")
            #expect((result.action == .read) == result.isAllowedReadOnly, "\(text)")
            if result.isDestructive { #expect(result.action == .delete, "\(text)") }
        }
    }
}
