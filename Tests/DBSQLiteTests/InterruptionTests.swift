import DBCore
import Foundation
import Testing
@testable import DBSQLite

@Suite struct InterruptionTests {
    let folder: Folder
    let path: String
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    private static let endless = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n"

    /// Waits until the session is busy with something else, so that a cancellation has something to stop.
    private func start(_ sql: String, _ session: SQLiteSession) async throws -> Task<[ResultSet], any Error> {
        let work = Task { try await session.execute(sql, options: ExecuteOptions()) }
        try await Task.sleep(for: .milliseconds(100))
        return work
    }

    @Test(arguments: [SessionPurpose.agent(readOnly: true), .interactive(readOnly: false)]) func cancelStopsAQuery(_ purpose: SessionPurpose) async throws {
        let session = try await open(path, purpose)
        for _ in 0..<3 {
            let work = try await start(Self.endless, session)
            await session.cancel()
            await #expect(throws: DBError.cancelled) { try await work.value }
            // The next one is not affected.
            #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
        }
    }

    @Test func cancellingTheTaskStopsItsQueryAndNoOther() async throws {
        let session = try await open(path)
        let first = try await start(Self.endless, session)
        // It waits for its turn, and its cancellation must not reach the first one.
        let second = Task { try await session.execute("DELETE FROM customers", options: ExecuteOptions()) }
        second.cancel()
        try await Task.sleep(for: .milliseconds(50))
        first.cancel()
        await #expect(throws: DBError.cancelled) { try await first.value }
        await #expect(throws: DBError.cancelled) { try await second.value }
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
    }

    @Test func cancellingNothingDoesNothing() async throws {
        let session = try await open(path)
        await session.cancel()
        #expect(try await session.value("SELECT 1") == .int(1))
    }

    @Test func timesOutForEachStatement() async throws {
        let session = try await open(path, .agent(readOnly: true))
        await #expect(throws: DBError.timeout("The statement took too long and was stopped.")) { try await session.one(Self.endless, timeout: .milliseconds(50)) }
        await #expect(throws: DBError.timeout("The statement took too long and was stopped.")) { try await session.one("SELECT 1", timeout: .zero) }
        #expect(try await session.one("SELECT 1", timeout: .seconds(100_000_000_000)).rows == [[.int(1)]])
        // It does not last for the next one.
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
    }

    @Test func aStoppedChangeIsUndone() async throws {
        let session = try await open(path)
        let sql = "WITH RECURSIVE n(i) AS (SELECT 10 UNION ALL SELECT i + 1 FROM n) INSERT INTO customers (id, name) SELECT i, 'x' FROM n"
        await #expect(throws: DBError.timeout("The statement took too long and was stopped.")) { try await session.one(sql, timeout: .milliseconds(100)) }
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
        #expect(!folder.names.contains("shop.db-journal"))
    }

    @Test func closingStopsWhatRuns() async throws {
        let session = try await open(path)
        let work = try await start(Self.endless, session)
        await session.close()
        await #expect(throws: DBError.self) { try await work.value }
        #expect(!session.isAlive)
        // Nobody holds the file any more.
        try OtherApp(path).run("PRAGMA busy_timeout = 0; DROP TABLE orders")
    }

    /// Most of the time of this is inside of one instruction of SQLite, which nobody can stop: the limits keep each one short.
    @Test(arguments: [
        "SELECT count(*) FROM (SELECT hex(randomblob(1000000)) AS a FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n) ORDER BY a)",
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n WHERE printf('%.*c', 100000, char(97 + i % 2)) LIKE '%a%a%a%a%b'",
        "SELECT count(*) FROM sqlite_schema a, sqlite_schema b, sqlite_schema c, json_each('[' || replace(hex(zeroblob(1000)), '0', '1,') || '1]') d, json_each(printf('[%.*c1]', 1, ' ')) e, "
            + "(WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n)",
    ]) func hostileQueriesStopInTime(_ sql: String) async throws {
        let session = try await open(path, .agent(readOnly: true)), clock = ContinuousClock()
        let time = await clock.measure { await #expect(throws: DBError.self) { try await session.one(sql, timeout: .milliseconds(200)) } }
        #expect(time < .seconds(10))
    }
}

/// LITE-3: the app that owns the file is there too.
@Suite struct ContentionTests {
    let folder: Folder
    let path: String
    init() throws {
        folder = try Folder()
        path = try makeFile(folder, .shop)
    }

    @Test func waitsForTheOtherApp() async throws {
        let session = try await open(path)
        let other = try OtherApp(path)
        try other.run("BEGIN EXCLUSIVE")
        let work = Task { try await session.value("SELECT count(*) FROM customers") }
        try await Task.sleep(for: .milliseconds(150))
        try other.run("DELETE FROM customers WHERE id = 3; COMMIT")
        #expect(try await work.value == .int(2))
    }

    @Test func givesUpAndExplainsIt() async throws {
        let other = try OtherApp(path)
        try other.run("BEGIN EXCLUSIVE")
        let text = "The file is in use by another app, which did not let go of it in time. Try again. (SQLITE_BUSY)"
        #expect(await message { _ = try await SQLiteSession.open(SQLiteFile(path: path), purpose: .agent(readOnly: true), connectTimeout: .milliseconds(100)) } == text)
        try other.run("COMMIT")
        let session = try await open(path, tuning: .init(patience: .milliseconds(100)))
        try other.run("BEGIN EXCLUSIVE")
        #expect(await message { _ = try await session.one("SELECT * FROM customers") } == text)
        #expect(await message { _ = try await session.one("DELETE FROM customers") } == text)
        try other.run("COMMIT")
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
    }

    @Test func aWaitCanBeCancelled() async throws {
        let session = try await open(path), other = try OtherApp(path)
        try other.run("BEGIN EXCLUSIVE")
        let work = Task { try await session.one("SELECT * FROM customers") }
        try await Task.sleep(for: .milliseconds(100))
        let clock = ContinuousClock()
        let time = await clock.measure {
            work.cancel()
            await #expect(throws: DBError.cancelled) { try await work.value }
        }
        #expect(time < .seconds(2))
        await #expect(throws: DBError.timeout("The statement took too long and was stopped.")) { try await session.one("SELECT * FROM customers", timeout: .milliseconds(100)) }
    }

    /// A reader that stays would make the other app wait for as long as the user looks at a page.
    @Test func leavesNoLock() async throws {
        let session = try await open(path), other = try OtherApp(path)
        try other.run("PRAGMA busy_timeout = 0")
        _ = try await session.browse(BrowseRequest(object: ObjectRef(name: "customers"), limit: 1))
        _ = try await session.one("SELECT * FROM customers", rowLimit: 1)
        _ = try await session.describe(ObjectRef(name: "orders"))
        _ = try? await session.one("SELECT abs(-9223372036854775808) FROM customers")
        try other.run("DROP TABLE orders; VACUUM")
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["customers", "spent"])
    }

    @Test func readsAWalFileWhileAnotherAppWrites() async throws {
        let other = try OtherApp(path)
        try other.run("PRAGMA journal_mode = WAL; BEGIN IMMEDIATE; DELETE FROM orders")
        let session = try await open(path, .agent(readOnly: true))
        #expect(try await session.value("SELECT count(*) FROM orders") == .int(3))
        try other.run("COMMIT")
        #expect(try await session.value("SELECT count(*) FROM orders") == .int(0))
    }
}

@Suite struct ThreadTests {
    private func threadCount() -> Int {
        var threads: thread_act_array_t?, count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS else { return 0 }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    /// Each session has a thread, which ends with it, and also when nobody closes the session.
    @Test func aThreadEndsWithItsSession() async throws {
        let folder = try Folder(), path = try makeFile(folder, .shop), before = threadCount()
        for number in 0..<300 {
            let session = try await open(path, .agent(readOnly: true))
            #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
            if number.isMultiple(of: 2) { await session.close() }
        }
        for _ in 0..<200 where threadCount() > before + 100 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(threadCount() < before + 100)
    }

    /// Calls from everywhere run one at a time.
    @Test func takesCallsFromManyTasks() async throws {
        let folder = try Folder(), session = try await open(try makeFile(folder, "CREATE TABLE t (a); INSERT INTO t VALUES (0)"))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<200 { group.addTask { _ = try await session.one("BEGIN; UPDATE t SET a = a + 1; COMMIT") } }
            try await group.waitForAll()
        }
        #expect(try await session.value("SELECT a FROM t") == .int(200))
    }
}
