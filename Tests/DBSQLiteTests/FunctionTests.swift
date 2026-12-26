import DBCore
import Foundation
import Synchronization
import System
import Testing
@testable import DBSQLite

/// The functions that the app puts in the place of the ones of SQLite, so that they can be stopped.
@Suite struct FunctionTests {
    let folder: Folder
    let path: String
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    // MARK: The same results

    private static let calls = ["instr(A, B)", "replace(A, B, C)", "trim(A)", "trim(A, B)", "ltrim(A)", "ltrim(A, B)", "rtrim(A)", "rtrim(A, B)", "unhex(A, B)", "json_patch(A, B)", "jsonb_patch(A, B)"]
    private static let values = [
        "NULL", "''", "X''", "5", "-12.5", "1e300", "'5'", "' '", "'  a b  '", "'aaa'", "'a'", "'aa'", "'ab'", "'abcabcab'", "'bc'", "'ñandú'", "'ñ'", "'ú'", "'日本語日本'", "'本'", "'😀a😀'", "'😀'", "X'61'", "X'6161'",
        "X'C3B1'", "X'B1'", "CAST(X'B1C3B161' AS TEXT)", "CAST(X'B1' AS TEXT)", "CAST(X'C3' AS TEXT)", "CAST(X'80808061' AS TEXT)", "X'80808061'", "CAST(X'610062' AS TEXT)", "CAST(X'0061' AS TEXT)", "X'610062'", "X'00'",
        "'4142'", "'41 42'", "'41-4'", "'zz'", "'{\"a\":1,\"b\":{\"c\":2}}'", "'{\"a\":null,\"b\":{\"d\":[3]}}'", "'[1'", "jsonb('{\"a\":1}')",
    ]

    /// The indexes and the generated columns of a file can have them, so any difference would damage it.
    @Test func giveWhatSQLiteGives() throws {
        let handle = try SQLiteHandle(path: path, role: .session(isReadOnly: false, isAgent: false)), plain = try OtherApp(path)
        // One statement for each: an error in one row would hide the others.
        func compare(_ call: String) {
            let sql = "SELECT coalesce(hex(CAST(\(call) AS BLOB)), '') || typeof(\(call))"
            let expected = Result { try plain.texts(sql) }, given = try? handle.text(sql)
            #expect(given == (try? expected.get())?.first, "\(call)")
        }
        for call in Self.calls {
            for first in Self.values {
                for second in call.contains("B") ? Array(Self.values.shuffled().prefix(8)) : ["''"] {
                    let third = Self.values.randomElement()!
                    compare(call.replacing("A", with: first).replacing("B", with: second).replacing("C", with: third))
                }
            }
        }
        for _ in 0..<800 {
            func text(_ longest: Int) -> String {
                let bytes = (0..<Int.random(in: 0...longest)).map { _ in ["61", "62", "20", "C3B1", "C3", "B1", "F09F9880", "61"].randomElement()! }.joined()
                return Bool.random() ? "X'\(bytes)'" : "CAST(X'\(bytes)' AS TEXT)"
            }
            compare(Self.calls.prefix(8).randomElement()!.replacing("A", with: text(200)).replacing("B", with: text(3)).replacing("C", with: text(4)))
        }
        // Longer than what it looks at in one go.
        for (first, second) in [("replace(hex(zeroblob(60000)), '0', 'a') || 'b' || replace(hex(zeroblob(9)), '0', 'c')", "replace(hex(zeroblob(40000)), '0', 'a') || 'b'"), ("replace(hex(zeroblob(200000)), '0', 'ab')", "'ab'")] {
            for call in Self.calls.prefix(8) { compare("length(\(call.replacing("A", with: first).replacing("B", with: second).replacing("C", with: "'xyz'")))") }
        }
        #expect(try handle.text("SELECT json_array(json_patch('{\"a\":1}', '{\"b\":2}'))") == #"[{"a":1,"b":2}]"#)
    }

    @Test func worksWithTheIndexesOfAFile() async throws {
        let path = try makeFile(folder, """
            CREATE TABLE t (a, b AS (replace(a, 'x', 'y')) STORED, c AS (trim(a, ' x')) VIRTUAL); CREATE INDEX i ON t (instr(a, 'z'), rtrim(a)); CREATE INDEX j ON t (c);
            INSERT INTO t (a) VALUES ('x y z '), ('zxz'), (NULL);
            """, name: "index.db")
        let session = try await open(path)
        #expect(try await session.one("SELECT a FROM t WHERE instr(a, 'z') = 5").rows == [[.text("x y z ")]])
        #expect(try await session.one("EXPLAIN QUERY PLAN SELECT a FROM t WHERE instr(a, 'z') = 5").rows[0].last?.displayText?.contains("INDEX i") == true)
        _ = try await session.one("INSERT INTO t (a) VALUES (' xzx '); UPDATE t SET a = 'xx z' WHERE a = 'zxz'")
        #expect(try OtherApp(path).texts("PRAGMA integrity_check") == ["ok"])
        #expect(try await session.value("PRAGMA integrity_check") == .text("ok"))
        // An index is still used for these.
        _ = try await session.one("CREATE INDEX k ON t (a COLLATE NOCASE)")
        #expect(try await session.one("EXPLAIN QUERY PLAN SELECT a FROM t WHERE a LIKE 'xz%'").rows[0].last?.displayText?.contains("INDEX k") == true)
    }

    // MARK: They stop

    /// Each of these takes minutes or hours. Most of their values are longer than the ones of an agent.
    private static let slow = [
        "SELECT instr(zeroblob(60000000), CAST(zeroblob(30000000) || 'x' AS BLOB))",
        "SELECT instr(replace(hex(zeroblob(8000000)), '0', 'a'), replace(hex(zeroblob(4000000)), '0', 'a') || 'b')",
        "SELECT length(replace(replace(hex(zeroblob(8000000)), '0', 'a'), replace(hex(zeroblob(4000000)), '0', 'a') || 'b', 'c'))",
        "SELECT length(rtrim(replace(hex(zeroblob(8000000)), '0', 'a'), replace(hex(zeroblob(2000000)), '0', 'b') || 'a'))",
        "SELECT length(ltrim(replace(hex(zeroblob(8000000)), '0', 'a'), replace(hex(zeroblob(2000000)), '0', 'b') || 'a'))",
        "SELECT length(trim(replace(hex(zeroblob(8000000)), '0', 'a'), replace(hex(zeroblob(2000000)), '0', 'b') || 'a'))",
    ]

    @Test(arguments: slow) func stopInTime(_ sql: String) async throws {
        let session = try await open(path, .interactive(readOnly: true)), clock = ContinuousClock()
        let time = await clock.measure {
            await #expect(throws: DBError.timeout("The statement took too long and was stopped.")) { try await session.one(sql, timeout: .milliseconds(200)) }
        }
        #expect(time < .seconds(4))
        #expect(session.isAlive)
        let work = try await start(sql, session)
        #expect(await clock.measure { await session.close() } < .seconds(3))
        await #expect(throws: DBError.cancelled) { try await work.value }
    }

    @Test func theOnesThatCannotStopTakeNoLongValues() async throws {
        for purpose in [SessionPurpose.agent(readOnly: true), .interactive(readOnly: false)] {
            let session = try await open(path, purpose), clock = ContinuousClock()
            let time = await clock.measure {
                for sql in ["SELECT unhex(replace(hex(zeroblob(1000000)), '0', 'z'), replace(hex(zeroblob(1000000)), '0', 'y') || 'z')",
                            "SELECT json_patch((SELECT json_group_object('a' || i, 1) FROM n), (SELECT json_group_object('b' || i, 1) FROM n))",
                            "SELECT jsonb_patch((SELECT json_group_object('a' || i, 1) FROM n), (SELECT json_group_object('b' || i, 1) FROM n))"] {
                    let numbers = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) "
                    #expect(await message { _ = try await session.one(numbers + sql) }.contains("are too long together"))
                }
                for name in ["LIKE", "GLOB"] {
                    #expect(await message { _ = try await session.one("SELECT 'a' \(name) replace(hex(zeroblob(300)), '0', 'a')") }.hasPrefix("LIKE or GLOB pattern too complex"))
                }
            }
            #expect(time < .seconds(5))
            // What people do goes on.
            #expect(try await session.value("SELECT json_patch(json_group_array(value), '{\"a\":1}') FROM json_each('[1,2]')") == .text(#"{"a":1}"#))
            #expect(try await session.value("SELECT length(unhex(hex(zeroblob(1000000)) || ' ', ' '))") == .int(1_000_000))
        }
    }

    /// What only lists something needs no long values, and a hostile file can use them there.
    @Test func theListsHaveLowerLimits() throws {
        let handle = try SQLiteHandle(path: path, role: .session(isReadOnly: true, isAgent: false)), sql = "SELECT length(zeroblob(9000000))"
        #expect(throws: DBError.self) { try handle.withLowLimits { try handle.run(sql) } }
        #expect(try handle.text(sql) == "9000000")
    }

    /// A full-text table reads this one to connect, which happens as soon as somebody lists the tables.
    @Test func aHostileFileCannotHangTheLists() async throws {
        let path = try makeFile(folder, """
            CREATE VIRTUAL TABLE f USING fts5(a); DROP TABLE f_config;
            CREATE VIEW f_config AS SELECT 'version' AS k, instr(replace(hex(zeroblob(2000000)), '0', 'a'), replace(hex(zeroblob(1000000)), '0', 'a') || 'b') AS v;
            CREATE VIRTUAL TABLE g USING fts5(a); DROP TABLE g_config; CREATE VIEW g_config AS SELECT 'version' AS k, length(zeroblob(9000000)) AS v;
            """, name: "hostile.db")
        let session = try await open(path, .agent(readOnly: true)), clock = ContinuousClock()
        let work = Task { try await session.listObjects(schema: nil) }
        try await Task.sleep(for: .milliseconds(200))
        let time = await clock.measure {
            work.cancel()
            _ = await work.result
            await session.close()
        }
        #expect(time < .seconds(3))
        let file = try FileDescriptor.open(path, .readOnly), inspection = Task { try await SQLiteDatabaseFile.inspect(try DumpReader(file), folder: folder.url) }
        try await Task.sleep(for: .milliseconds(200))
        inspection.cancel()
        #expect(await clock.measure { _ = await inspection.result } < .seconds(3))
        try file.close()
    }
}

/// What is left, which SQLite never stops: a `LIKE` with a long text, or `snippet` with many matches.
@Suite struct LostSessionTests {
    let folder: Folder
    let path: String
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    /// Some seconds of one instruction, after some short ones that `start` can see.
    private static let stuck = """
        SELECT hex(zeroblob(8000000 + 0 * c)) LIKE '%\(String(repeating: "0", count: 240))b'
        FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500) SELECT count(*) AS c FROM n)
        """

    /// Starts it, and waits for the long instruction: SQLite is working and asks nothing any more.
    private func startStuck(_ session: SQLiteSession, timeout: Duration? = nil) async throws -> Task<[ResultSet], any Error> {
        let work = try await start(Self.stuck, session, timeout: timeout), hasAsked = Atomic(false)
        defer { session.interruption.observe(nil) }
        repeat {
            hasAsked.store(false, ordering: .relaxed)
            session.interruption.observe { hasAsked.store(true, ordering: .relaxed) }
            try await Task.sleep(for: .milliseconds(100))
        } while hasAsked.load(ordering: .relaxed)
        return work
    }

    private var tuning: SQLiteSession.Tuning {
        var tuning = SQLiteSession.Tuning()
        tuning.grace = .milliseconds(200)
        return tuning
    }

    @Test func nobodyWaitsForEver() async throws {
        let session = try await open(path, .agent(readOnly: true), tuning: tuning), work = try await startStuck(session, timeout: .milliseconds(300))
        let next = Task { try await session.one("SELECT 1") }
        #expect(await message { _ = try await work.value } == "The statement took too long and SQLite did not stop it in time, so the session was closed.")
        #expect(!session.isAlive)
        #expect(await message { _ = try await next.value }.contains("the session cannot be used any more"))
        #expect(await message { _ = try await session.listObjects(schema: nil) }.contains("the session cannot be used any more"))
        await session.close()
        #expect(isWorking(session))
        // The thread ends by itself, and lets the file go.
        let other = try OtherApp(path)
        for _ in 0..<300 where (try? other.run("DROP TABLE IF EXISTS orders")) == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try other.texts("SELECT count(*) FROM sqlite_schema WHERE name = 'orders'") == ["0"])
    }

    /// SQLite does not wait for this one, and says that the disk failed.
    @Test func explainsAWaitForItself() async throws {
        let reader = try await open(path, .agent(readOnly: true)), writer = try await open(path), work = try await startStuck(reader)
        #expect(await message { _ = try await writer.one("DELETE FROM customers") } == "The file is in use by another session of \(AppIdentity.appName). Try again. (SQLITE_IOERR)")
        _ = try await work.value
        #expect(try await writer.one("DELETE FROM customers").affectedRows == 3)
    }

    @Test func aCancelledStatementAndACloseEndToo() async throws {
        for isReadOnly in [true, false] {
            let session = try await open(path, .interactive(readOnly: isReadOnly), tuning: tuning), work = try await startStuck(session)
            // It waits for its turn, and never runs.
            let second = Task { try await session.one("DELETE FROM customers") }
            work.cancel()
            let text = await message { _ = try await work.value }
            #expect(isReadOnly ? text == DBError.cancelled.localizedDescription : text.contains("It is not known if it will change something"))
            _ = await second.result
            await session.close()
            #expect(isWorking(session))
            for _ in 0..<600 where isWorking(session) { try await Task.sleep(for: .milliseconds(100)) }
            #expect(!isWorking(session))
        }
        #expect(try OtherApp(path).texts("SELECT count(*) FROM customers") == ["3"])
    }

    /// The call that was told to stop did not end yet: whoever has an answer did not wait for it, however slow this Mac is now.
    private func isWorking(_ session: SQLiteSession) -> Bool { session.interruption.reason != nil }
}

/// Where SQLite sorts and groups.
@Suite struct TemporaryFileTests {
    let folder: Folder
    let path: String
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    private static func sorted(_ megabytes: Int) -> String {
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(megabytes)) SELECT length(b) FROM (SELECT zeroblob(1000000) || i AS b FROM n ORDER BY b DESC) LIMIT 1"
    }
    private static let grouped = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM (SELECT DISTINCT hex(zeroblob(500)) || i FROM n)"

    @Test func aReaderCannotFillTheDisk() async throws {
        var tuning = SQLiteSession.Tuning()
        tuning.agentTemporaryBytes = 40 << 20
        let session = try await open(path, .agent(readOnly: true), tuning: tuning)
        for sql in [Self.sorted(400), Self.grouped] {
            #expect(await message { _ = try await session.one(sql, timeout: .seconds(60)) }
                == "The statement was stopped because it needs more than 41.9 MB of temporary files, which is the most for an agent. Sort, group or join fewer rows, or leave out the columns with long values. (SQLITE_FULL)")
        }
        // What it had is free again, so this is not the end of the session.
        for _ in 0..<3 { #expect(try await session.value(Self.sorted(25)) != .null) }
        #expect(try await open(path, .agent(readOnly: false), tuning: tuning).value(Self.sorted(80)) != .null)
    }

    @Test func leavesRoomInTheDisk() throws {
        let handle = try SQLiteHandle(path: path, role: .session(isReadOnly: false, isAgent: false))
        handle.temporaryFiles.limit(to: nil, leaving: .max / 2)
        // Small ones always work.
        #expect(try handle.text(Self.sorted(15)) != nil)
        #expect(throws: DBError.server(ServerError(message: "The statement was stopped because its temporary files were about to fill the disk of this Mac. Sort, group or join fewer rows, or leave out the columns with long values.", code: "SQLITE_FULL"))) {
            try handle.run(Self.sorted(200))
        }
        handle.temporaryFiles.limit(to: nil)
        #expect(try handle.text(Self.sorted(80)) != nil)
        // Also its own tables, and what they had goes away with them.
        handle.temporaryFiles.limit(to: 20 << 20)
        #expect(throws: DBError.self) { try handle.run("CREATE TEMP TABLE t AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100) SELECT randomblob(1000000) AS a FROM n") }
        #expect(try handle.text("SELECT 1") == "1")
    }

    /// Then nothing would be in the files that have a limit.
    @Test func anAgentCannotSortInMemory() async throws {
        let session = try await open(path, .agent(readOnly: false))
        for name in ["temp_store = MEMORY", "cache_size = -100000000", "cache_spill = OFF", "main.cache_size(9999999)"] {
            #expect(await message { _ = try await session.one("PRAGMA \(name); SELECT 1") }.contains("is not for agents"))
        }
        #expect(try await session.value("PRAGMA temp_store") == .int(0))
    }
}
