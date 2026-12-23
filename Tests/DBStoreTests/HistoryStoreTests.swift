import DBCore
import DBStore
import Foundation
import Testing

@Suite struct HistoryStoreTests {
    private let folder = TemporaryFolder()
    private let connectionID = UUID()

    private func entry(_ statement: String, origin: HistoryOrigin = .user, connection: String = "Shop", connectionID: UUID? = nil,
                       database: String? = "shop", error: String? = nil) -> HistoryEntry {
        HistoryEntry(connectionID: connectionID ?? self.connectionID, connectionName: connection, engine: .postgres, database: database,
                     origin: origin, statement: statement, status: error == nil ? .succeeded : .failed, errorMessage: error)
    }

    private func request(_ statement: String, _ status: HistoryStatus, wasAnswered: Bool? = nil) -> HistoryEntry {
        HistoryEntry(connectionID: connectionID, connectionName: "Shop", engine: .postgres, origin: .agent, statement: statement, status: status, wasAnswered: wasAnswered)
    }

    private func statements(_ store: HistoryStore, _ filter: HistoryFilter = HistoryFilter()) async throws -> [String] {
        try await store.page(matching: filter).entries.map(\.statement)
    }

    @Test func keepsEveryFieldAcrossLaunches() async throws {
        let full = HistoryEntry(date: Date(timeIntervalSinceReferenceDate: 812_345_678.25), connectionID: connectionID, connectionName: "Tienda 🛒",
                                engine: .mysql, database: "ventas", origin: .agent, statement: "SELECT 'a\0b', 'ñ'\n-- fin", status: .failed,
                                duration: 0.125, rowCount: 42, errorMessage: "timeout", details: Data([0, 1, 255]))
        let minimal = HistoryEntry(connectionID: nil, connectionName: "", engine: nil, origin: .agent, statement: "", status: .blocked, details: Data())
        do {
            let store = HistoryStore(url: folder.database)
            #expect(try await store.record(full) == full)
            try await store.record(minimal)
        }
        let entries = try await HistoryStore(url: folder.database).page().entries
        #expect(entries.last == full)
        #expect(entries.first?.connectionID == nil && entries.first?.engine == nil && entries.first?.duration == nil && entries.first?.rowCount == nil)
        #expect(entries.first?.details == Data())
        #expect(entries.map(\.isStatementComplete) == [true, true])
    }

    @Test func onlyTheUserCanReadTheFiles() async throws {
        let store = HistoryStore(url: folder.database)
        try await store.record(entry("SELECT 1"))
        #expect(try folder.permissions("nested") == 0o700)
        for file in ["history.sqlite", "history.sqlite-wal", "history.sqlite-shm"] { #expect(try folder.permissions("nested/" + file) == 0o600) }
    }

    @Test func tightensThePermissionsOfAnOldFile() async throws {
        try await HistoryStore(url: folder.database).record(entry("SELECT 1"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.database.path(percentEncoded: false))
        #expect(try await statements(HistoryStore(url: folder.database)) == ["SELECT 1"])
        #expect(try folder.permissions("nested/history.sqlite") == 0o600)
    }

    @Test func refusesASymbolicLink() async throws {
        try FileManager.default.createDirectory(at: folder.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = folder.url.appending(path: "target")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: folder.database, withDestinationURL: target)
        await #expect(throws: StoreError.self) { try await HistoryStore(url: folder.database).record(entry("SELECT 1")) }
        #expect(try Data(contentsOf: target).isEmpty)
    }

    @Test func pagesFromNewestToOldestWhileEntriesArrive() async throws {
        let store = HistoryStore(url: folder.database)
        for number in 1...5 { try await store.record(entry("SELECT \(number)")) }
        let first = try await store.page(limit: 2)
        #expect(first.entries.map(\.statement) == ["SELECT 5", "SELECT 4"])
        try await store.record(entry("SELECT 6"))
        try await store.delete(first.entries[1].id)
        let second = try await store.page(after: first.next, limit: 2)
        #expect(second.entries.map(\.statement) == ["SELECT 3", "SELECT 2"])
        let last = try await store.page(after: second.next, limit: 2)
        #expect(last.entries.map(\.statement) == ["SELECT 1"])
        #expect(last.next == nil)
    }

    @Test func aFullLastPageHasNoNextPage() async throws {
        let store = HistoryStore(url: folder.database)
        for number in 1...2 { try await store.record(entry("SELECT \(number)")) }
        #expect(try await store.page(limit: 2).next == nil)
        #expect(try await store.page(limit: 0).entries.count == 1)
        #expect(try await store.page(limit: .max).entries.count == 2)
    }

    @Test(arguments: [
        ("users", ["SELECT * FROM users WHERE name = 'O\"Brien'", "select id from app_USERS"]),
        ("SERS", ["SELECT * FROM users WHERE name = 'O\"Brien'", "select id from app_USERS"]),
        ("users brien", ["SELECT * FROM users WHERE name = 'O\"Brien'"]),
        ("o\"brien", ["SELECT * FROM users WHERE name = 'O\"Brien'"]),
        ("id", ["select id from app_USERS"]),
        ("100%", ["SELECT '100%'"]),
        ("0%", ["SELECT '100%'"]),
        ("%", ["SELECT '100%'"]),
        ("_u", ["select id from app_USERS"]),
        ("\\", []),
        ("\" OR statement:*", []),
        ("NEAR(", []),
        ("billing", ["SELECT 2"]),
        ("ledger", ["SELECT 2"]),
        ("  \n ", ["SELECT * FROM users WHERE name = 'O\"Brien'", "select id from app_USERS", "SELECT '100%'", "SELECT 2"]),
        ("\0", ["SELECT * FROM users WHERE name = 'O\"Brien'", "select id from app_USERS", "SELECT '100%'", "SELECT 2"]),
    ])
    func searches(_ text: String, _ expected: [String]) async throws {
        let store = HistoryStore(url: folder.database)
        for statement in ["SELECT * FROM users WHERE name = 'O\"Brien'", "select id from app_USERS", "SELECT '100%'"] { try await store.record(entry(statement)) }
        try await store.record(entry("SELECT 2", connection: "Billing", database: "ledger"))
        #expect(try await statements(store, HistoryFilter(text: text)).sorted() == expected.sorted())

        // The same answers without the full-text index, as on a system whose SQLite lacks it.
        try folder.sql("DROP TRIGGER history_search_insert; DROP TRIGGER history_search_delete; DROP TABLE history_search")
        #expect(try await statements(HistoryStore(url: folder.database), HistoryFilter(text: text)).sorted() == expected.sorted())
    }

    @Test func filtersByConnectionAndOrigin() async throws {
        let store = HistoryStore(url: folder.database), other = UUID()
        try await store.record(entry("SELECT 1"))
        try await store.record(entry("SELECT 2", origin: .agent))
        try await store.record(entry("SELECT 3", connectionID: other))
        #expect(try await statements(store, HistoryFilter(connectionID: other)) == ["SELECT 3"])
        #expect(try await statements(store, HistoryFilter(origin: .agent)) == ["SELECT 2"])
        #expect(try await statements(store, HistoryFilter(text: "select", connectionID: connectionID, origin: .user)) == ["SELECT 1"])
    }

    @Test func agentsCannotPushTheUserHistoryOut() async throws {
        let store = HistoryStore(url: folder.database, retentionLimit: 3)
        try await store.record(entry("SELECT 'mine'"))
        for number in 1...10 { try await store.record(entry("SELECT \(number)", origin: .agent)) }
        #expect(try await statements(store) == ["SELECT 10", "SELECT 9", "SELECT 8", "SELECT 'mine'"])
        #expect(try await statements(store, HistoryFilter(text: "SELECT 7")).isEmpty)
    }

    /// SEC-3: a process can send any number of requests that nobody has to answer. They must not erase the record of the others.
    @Test func requestsThatNobodyAnsweredCannotPushOutTheOthers() async throws {
        let store = HistoryStore(url: folder.database, retentionLimit: 4, unansweredRetentionLimit: 2)
        let kept: [HistoryStatus] = [.succeeded, .failed, .outcomeUnknown, .denied, .cancelled]
        for status in kept { try await store.record(request("SELECT '\(status)'", status, wasAnswered: true)) }
        for number in 1...20 {
            try await store.record(request("blocked \(number)", .blocked))
            try await store.record(request("withdrawn \(number)", .cancelled))
            // Paused agent access, a full queue, or nobody in front of the Mac.
            try await store.record(request("refused \(number)", .denied, wasAnswered: false))
            try await store.record(request("unreadable \(number)", .failed, wasAnswered: false))
        }
        #expect(try await statements(store).sorted() == [
            "SELECT 'cancelled'", "SELECT 'denied'", "SELECT 'failed'", "SELECT 'outcomeUnknown'", "SELECT 'succeeded'", "blocked 19", "blocked 20",
            "refused 19", "refused 20", "unreadable 19", "unreadable 20", "withdrawn 19", "withdrawn 20",
        ])
    }

    /// Whoever does not say if the user answered cannot push out what ran either.
    @Test func denialsCannotPushOutWhatRan() async throws {
        let store = HistoryStore(url: folder.database, retentionLimit: 2)
        try await store.record(request("DELETE FROM orders WHERE id = 1042", .succeeded))
        for number in 1...5 { try await store.record(request("SELECT \(number)", .denied)) }
        #expect(try await statements(store) == ["SELECT 5", "SELECT 4", "DELETE FROM orders WHERE id = 1042"])
    }

    @Test func defaultLimitsKeepWhatWasApproved() async throws {
        let store = HistoryStore(url: folder.database)
        try await store.record(request("DELETE FROM orders WHERE id = 1042", .succeeded))
        for number in 1...1_200 { try await store.record(request("SELECT \(number)", .blocked)) }
        #expect(try await statements(store, HistoryFilter(text: "orders")) == ["DELETE FROM orders WHERE id = 1042"])
        #expect(try folder.sql("SELECT count(*) FROM history") == "1001")
    }

    @Test func upgradesAFileOfTheFirstVersion() async throws {
        for (statement, status) in [("a", HistoryStatus.succeeded), ("b", .blocked), ("c", .denied), ("d", .cancelled)] {
            try await HistoryStore(url: folder.database).record(request(statement, status))
        }
        try await HistoryStore(url: folder.database).record(request("Schema of orders", .succeeded))
        try folder.sql("DROP INDEX history_by_ending; ALTER TABLE history DROP COLUMN was_answered; ALTER TABLE history DROP COLUMN kind; \(Self.withoutFiles); PRAGMA user_version = 1")
        let store = HistoryStore(url: folder.database)
        #expect(try await store.page().entries.map(\.wasAnswered) == [true, false, true, false, true])
        #expect(try await store.page().entries.map(\.kind) == [.schemaRequest, .statement, .statement, .statement, .statement])
        try await store.record(request("newer", .denied, wasAnswered: false))
        #expect(try await store.page(matching: HistoryFilter(text: "newer")).entries.map(\.wasAnswered) == [false])
        #expect(try folder.sql("PRAGMA user_version") == "4")
    }

    private static let withoutFiles = "ALTER TABLE history DROP COLUMN file_path; ALTER TABLE history DROP COLUMN file_bytes"

    /// The version before dumps.
    @Test func upgradesAFileWithoutDumps() async throws {
        let before = [request("SELECT 1", .succeeded), request("Schema of orders", .blocked), entry("DELETE FROM t", error: "no")]
        for entry in before { try await HistoryStore(url: folder.database).record(entry) }
        try folder.sql("\(Self.withoutFiles); PRAGMA user_version = 3")
        let store = HistoryStore(url: folder.database)
        #expect(try await store.page().entries == before.reversed())
        let dump = HistoryEntry(connectionID: connectionID, connectionName: "Shop", engine: .postgres, origin: .user, kind: .dump, statement: "Dump of users", status: .succeeded,
                                file: HistoryFile(path: "/tmp/a.dump", bytes: 5))
        #expect(try await store.record(dump) == dump)
        #expect(try await store.page(limit: 1).entries == [dump])
        #expect(try await statements(store, HistoryFilter(text: "orders")) == ["Schema of orders"])
        #expect(try folder.sql("PRAGMA user_version") == "4")
    }

    /// DMP-12
    @Test(arguments: HistoryOrigin.allCases) func dumpsAndRestoresAreNotStatements(_ origin: HistoryOrigin) async throws {
        let store = HistoryStore(url: folder.database)
        let files = [HistoryFile(path: "/Users/ada/ñ \"x\"/shop.dump", bytes: .max), HistoryFile(path: "/tmp/a.sql"), nil]
        let entries = zip([HistoryKind.dump, .restore, .statement], files).map { kind, file in
            HistoryEntry(connectionID: connectionID, connectionName: "Shop", engine: .postgres, database: "shop", origin: origin, kind: kind, statement: "Shop to a file", status: .succeeded,
                         duration: 3, rowCount: 7, file: file)
        }
        for entry in entries { #expect(try await store.record(entry) == entry) }
        #expect(try await HistoryStore(url: folder.database).page().entries == entries.reversed())
    }

    /// The record of the end of a request takes the place of the one that was written before it ran.
    @Test func anEntryReplacesTheOneWithItsIdentifier() async throws {
        let store = HistoryStore(url: folder.database)
        var running = request("DELETE FROM orders", .running)
        try await store.record(running)
        try await store.record(request("SELECT 2", .running))
        (running.status, running.rowCount) = (.succeeded, 7)
        try await store.record(running)
        let entries = try await store.page().entries
        #expect(entries.map(\.statement) == ["DELETE FROM orders", "SELECT 2"] && entries[0].rowCount == 7)
        #expect(try await statements(store, HistoryFilter(text: "orders")) == ["DELETE FROM orders"])
        // What was still running when the app ended.
        try await store.closeUnfinishedEntries("It ended.")
        #expect(try await store.page().entries.map(\.status) == [.succeeded, .outcomeUnknown])
        #expect(try await store.page().entries.map(\.errorMessage) == [nil, "It ended."])
    }

    /// CON-9: an agent may give a connection string as the name of a connection.
    @Test func neverWritesThePasswordOfAConnectionString() async throws {
        let store = HistoryStore(url: folder.database)
        for name in ["app:hunter2@db.example.com/shop", "postgres://app:hunter2@db.example.com/shop", "host=db user=app password = hunter2"] {
            let stored = try await store.record(HistoryEntry(connectionID: nil, connectionName: name, engine: nil, origin: .agent, statement: "SELECT 1", status: .blocked,
                                                             errorMessage: "No connection named “\(name)” is available."))
            #expect(stored.isStatementComplete)
        }
        #expect(try await store.page(matching: HistoryFilter(text: "app")).entries.count == 3)
        #expect(try !folder.allBytes().contains(Data("hunter2".utf8)))
        // The name of a connection that exists is the one that the user gave it.
        #expect(try await store.record(entry("SELECT 1", connection: "eu:main@home")).connectionName == "eu:main@home")
    }

    @Test func deletedEntriesLeaveNoTraceInTheFiles() async throws {
        let store = HistoryStore(url: folder.database), secret = entry("SELECT 'zebra-crossing'")
        try await store.record(secret)
        try await store.record(entry("SELECT 'kept-around'"))
        #expect(try folder.allBytes().contains(Data("zebra-crossing".utf8)))
        try await store.delete(secret.id)
        #expect(try await statements(store) == ["SELECT 'kept-around'"])
        #expect(try await statements(store, HistoryFilter(text: "zebra")).isEmpty)
        #expect(try !folder.allBytes().contains(Data("zebra-crossing".utf8)))
        try await store.delete(UUID())
    }

    @Test func clearsOneConnectionOrEverything() async throws {
        let store = HistoryStore(url: folder.database), other = UUID()
        try await store.record(entry("SELECT 'apple'"))
        try await store.record(entry("SELECT 'zebra-crossing'", connectionID: other))
        try await store.clear(connectionID: other)
        #expect(try await statements(store) == ["SELECT 'apple'"])
        #expect(try await statements(store, HistoryFilter(text: "apple")) == ["SELECT 'apple'"])
        #expect(try await statements(store, HistoryFilter(text: "zebra")).isEmpty)
        #expect(try !folder.allBytes().contains(Data("zebra-crossing".utf8)))

        try await store.clear()
        #expect(try await statements(store).isEmpty)
        // The index still follows the table afterwards.
        let kept = entry("SELECT 'banana'"), deleted = entry("SELECT 'bandana'")
        try await store.record(kept)
        try await store.record(deleted)
        try await store.delete(deleted.id)
        #expect(try await statements(store, HistoryFilter(text: "ban")) == ["SELECT 'banana'"])
        try folder.sql("INSERT INTO history_search(history_search, rank) VALUES ('integrity-check', 1)")
    }

    @Test func neverWritesSecrets() async throws {
        let store = HistoryStore(url: folder.database)
        let stored = try await store.record(entry("ALTER USER ada PASSWORD 'hunter2'", error: "syntax error at or near \"hunter2\""))
        #expect(stored.statement == "ALTER USER ada PASSWORD \(StatementRedactor.marker)")
        #expect(!stored.isStatementComplete)
        #expect(try await store.page().entries == [stored])
        #expect(try !folder.allBytes().contains(Data("hunter2".utf8)))
    }

    @Test func cutsLongStatementsAndSaysSo() async throws {
        let store = HistoryStore(url: folder.database)
        let long = "SELECT '" + String(repeating: "ñ", count: 200_000) + "'"
        let stored = try await store.record(entry(long))
        #expect(!stored.isStatementComplete)
        #expect(long.hasPrefix(stored.statement) && stored.statement.utf8.count > 60_000 && stored.statement.utf8.count <= 65_536)
        #expect(try await store.page().entries == [stored])
    }

    @Test func secretsBeyondTheScannedPartStayOutOfTheError() async throws {
        let store = HistoryStore(url: folder.database)
        let statement = "SELECT 1; " + String(repeating: " ", count: 5_000_000) + "ALTER USER ada PASSWORD hunter2"
        let stored = try await store.record(entry(statement, error: "syntax error at or near hunter2"))
        #expect(stored.errorMessage?.contains("hunter2") == false)
        #expect(!stored.isStatementComplete)
    }

    @Test func leavesAFileFromANewerVersionAsItWas() async throws {
        try await HistoryStore(url: folder.database).record(entry("SELECT 1"))
        try folder.sql("PRAGMA user_version = 99")
        await #expect(throws: StoreError.newerSchema(99)) { try await HistoryStore(url: folder.database).record(entry("SELECT 2")) }
        await #expect(throws: StoreError.newerSchema(99)) { try await SavedQueriesStore(url: folder.database).delete(UUID()) }
        #expect(try folder.sql("PRAGMA user_version") == "99")
        #expect(try folder.sql("SELECT count(*) FROM history") == "1")
    }

    @Test func reportsAFileThatIsNotADatabase() async throws {
        try FileManager.default.createDirectory(at: folder.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data(repeating: 0x41, count: 8_192)
        try garbage.write(to: folder.database)
        let store = HistoryStore(url: folder.database)
        await #expect(throws: StoreError.self) { try await store.page() }
        await #expect(throws: StoreError.self) { try await store.record(entry("SELECT 1")) }
        #expect(try Data(contentsOf: folder.database) == garbage)
    }

    @Test func skipsRowsItCannotUnderstand() async throws {
        let store = HistoryStore(url: folder.database)
        for number in 1...4 { try await store.record(entry("SELECT \(number)")) }
        try folder.sql("""
            UPDATE history SET status = 'dreaming' WHERE seq = 1; UPDATE history SET id = x'00ff' WHERE seq = 2;
            UPDATE history SET date = 9e999 WHERE seq = 3
            """)
        #expect(try await statements(store) == ["SELECT 4"])
    }

    /// The app opens the history and the saved queries at the same time, also the first time, when the file is new.
    @Test func storesCanOpenANewFileAtTheSameTime() async throws {
        for _ in 0..<30 {
            let folder = TemporaryFolder()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for number in 0..<8 { group.addTask { try await HistoryStore(url: folder.database).record(entry("SELECT \(number)")) } }
                try await group.waitForAll()
            }
            #expect(try folder.sql("SELECT count(*) FROM history") == "8")
        }
    }

    @Test func severalStoresShareTheFile() async throws {
        let stores = (0..<4).map { _ in HistoryStore(url: folder.database) }
        let queries = SavedQueriesStore(url: folder.database)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, store) in stores.enumerated() {
                for number in 0..<10 { group.addTask { try await store.record(entry("SELECT \(index * 10 + number)")) } }
            }
            group.addTask { try await queries.save(SavedQuery(connectionID: nil, engine: .postgres, name: "One", text: "SELECT 1")) }
            try await group.waitForAll()
        }
        #expect(Set(try await statements(stores[0])) == Set((0..<40).map { "SELECT \($0)" }))
        #expect(try folder.sql("PRAGMA integrity_check") == "ok")
    }
}
