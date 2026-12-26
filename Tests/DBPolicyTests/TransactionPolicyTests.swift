import DBCore
import DBPolicy
import Testing

/// TX-1: the user reads that a statement is in a transaction, so what ends one, or cannot be in one, is refused before.
struct TransactionPolicyTests {
    @Test(arguments: [
        (.postgres, "UPDATE t SET a = 1 WHERE b = 2"), (.postgres, "CREATE TABLE x (a int); INSERT INTO x VALUES (1); DROP TABLE x"), (.postgres, "CREATE INDEX i ON t (a)"),
        (.postgres, "SAVEPOINT a; DELETE FROM t; ROLLBACK TO a; RELEASE a"), (.postgres, "ROLLBACK TO SAVEPOINT a"), (.postgres, "SELECT 'COMMIT; VACUUM' -- COMMIT"), (.postgres, "(SELECT 1)"),
        (.postgres, "SELECT begin, vacuum FROM t"), (.postgres, "REFRESH MATERIALIZED VIEW CONCURRENTLY v"), (.postgres, "ALTER DATABASE shop SET work_mem = '1MB'"), (.postgres, "PREPARE p AS SELECT 1"),
        (.mysql, "INSERT INTO t VALUES (1); UPDATE t SET a = 2"), (.mysql, "SET @a = 1; SELECT @a"), (.mysql, "CREATE TEMPORARY TABLE x (a int)"), (.mysql, "LOAD DATA INFILE 'x' INTO TABLE t"),
        (.sqlite, "CREATE TABLE x (a); INSERT INTO x VALUES (1)"), (.sqlite, "PRAGMA table_info('t')"), (.sqlite, "CREATE TRIGGER g AFTER INSERT ON t BEGIN DELETE FROM u; END; DELETE FROM t"),
    ] as [(Engine, String)])
    func whatCanBeInside(_ engine: Engine, _ text: String) { #expect(TransactionPolicy.obstacle(in: text, engine: engine) == nil, "\(text)") }

    @Test(arguments: [
        (.postgres, "BEGIN"), (.postgres, "DELETE FROM t; COMMIT"), (.postgres, "/* a */ commit"), (.postgres, "END; DROP TABLE t"), (.postgres, "ROLLBACK"), (.postgres, "ABORT"), (.postgres, "START TRANSACTION"),
        (.postgres, "PREPARE TRANSACTION 'x'"), (.postgres, "VACUUM t"), (.postgres, "CREATE DATABASE x"), (.postgres, "DROP TABLESPACE x"), (.postgres, "ALTER SYSTEM SET a = 1"),
        (.postgres, "CREATE UNIQUE INDEX CONCURRENTLY i ON t (a)"), (.postgres, "REINDEX TABLE CONCURRENTLY t"), (.postgres, "SELECT 'a"),
        (.mysql, "CREATE TABLE x (a int)"), (.mysql, "INSERT INTO t VALUES (1); TRUNCATE t"), (.mysql, "ALTER TABLE t ADD b int"), (.mysql, "CALL p()"), (.mysql, "SET autocommit = 1"),
        (.mysql, "SET @a = 1, autocommit = 1"), (.mysql, "SET @@autocommit = 1"), (.mysql, "XA COMMIT 'x'"), (.mysql, "LOCK TABLES t WRITE"), (.mysql, "LOAD INDEX INTO CACHE t"),
        (.mysql, "SELECT 1 /*! ; COMMIT */"), (.mysql, "SELECT 1 /*M! ; COMMIT */"), (.mysql, "DROP TEMPORARY SEQUENCE s"),
        (.sqlite, "BEGIN IMMEDIATE"), (.sqlite, "DELETE FROM t; END"), (.sqlite, "VACUUM"), (.sqlite, "ATTACH 'x' AS y"), (.sqlite, "PRAGMA foreign_keys = OFF"),
        (.redis, "SET a 1"), (.mongodb, "db.t.deleteMany({})"), (.memcached, "set a 0 0 1"), (.bigquery, "DELETE FROM d.t WHERE TRUE"),
    ] as [(Engine, String)])
    func whatCannot(_ engine: Engine, _ text: String) { #expect(TransactionPolicy.obstacle(in: text, engine: engine) != nil, "\(text)") }
}
