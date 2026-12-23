import CSQLiteShim
import DBCore
import DBLanguage
import Foundation
import SQLite3
import System
import Testing
@testable import DBSQLite

/// A row is whole in memory before anybody sees it, and a few bytes of SQL can ask for a terabyte (LITE-4).
@Suite struct MemoryTests {
    let folder: Folder
    init() throws { folder = try Folder() }

    private static let refusal = "The statement was stopped, because it needs more memory than this app gives to one. Ask for fewer columns, or for shorter values."
    private static func columns(_ count: Int, of bytes: Int) -> String { (0..<count).map { "randomblob(\(bytes)) AS c\($0)" }.joined(separator: ", ") }
    private func tuning(_ megabytes: Int64) -> SQLiteSession.Tuning {
        var tuning = SQLiteSession.Tuning()
        (tuning.memory, tuning.agentMemory, tuning.temporaryFolder) = (megabytes << 20, megabytes << 20, folder.url)
        return tuning
    }

    @Test(arguments: [SessionPurpose.interactive(readOnly: true), .interactive(readOnly: false), .agent(readOnly: true)])
    func aViewCannotTakeAllTheMemory(_ purpose: SessionPurpose) async throws {
        let path = try makeFile(folder, "CREATE VIEW v AS SELECT \(Self.columns(40, of: 4_000_000)); CREATE TABLE t (a); INSERT INTO t VALUES (7);")
        let session = try await open(path, purpose, tuning: tuning(64))
        #expect(await message { _ = try await session.browse(BrowseRequest(object: ObjectRef(name: "v", kind: .view), limit: 1)) } == Self.refusal)
        // Also what no column of the result has.
        let lengths = (0..<40).map { "length(c\($0))" }.joined(separator: " + ")
        #expect(await message { _ = try await session.one("SELECT \(lengths) FROM (SELECT \(Self.columns(40, of: 4_000_000)) LIMIT 1)") } == Self.refusal)
        // It gave everything back.
        for _ in 0..<3 {
            #expect(try await session.one("SELECT \(Self.columns(5, of: 4_000_000))").rows.count == 1)
            #expect(try await session.value("SELECT a FROM t") == .int(7))
        }
    }

    /// Without anything special in the tuning.
    @Test func anAgentHasLess() async throws {
        let session = try await open(try makeFile(folder, .shop), .agent(readOnly: true))
        #expect(await message { _ = try await session.one("SELECT \(Self.columns(30, of: 67_000_000))") }.contains("SQLITE_TOOBIG"))
        #expect(await message { _ = try await session.one("SELECT \(Self.columns(30, of: 16_000_000))") } == Self.refusal)
        #expect(try await session.one("SELECT \(Self.columns(3, of: 16_000_000))").rows.count == 1)
    }

    @Test func aTransactionSaysWhatHappenedToIt() async throws {
        let session = try await open(try makeFile(folder, "CREATE TABLE t (a, b, c)"), tuning: tuning(32))
        _ = try await session.one("BEGIN; INSERT INTO t VALUES (1, 2, 3)")
        #expect(await message { _ = try await session.one("INSERT INTO t SELECT \(Self.columns(3, of: 20_000_000))") }.hasPrefix(Self.refusal))
        _ = try? await session.one("ROLLBACK")
        #expect(try await session.value("SELECT count(*) FROM t") == .int(0))
    }

    /// The header of a file can ask to keep all of its pages in memory.
    @Test func theFileDoesNotChooseHowManyPagesStay() async throws {
        let path = try makeFile(folder, "CREATE TABLE t (a); PRAGMA default_cache_size = 1000000;")
        #expect(try OtherApp(path).texts("PRAGMA cache_size") == ["1000000"])
        for purpose in [SessionPurpose.agent(readOnly: true), .interactive(readOnly: false)] {
            #expect(try await open(path, purpose).perform { try $0.text("PRAGMA main.cache_size") } == "-32768")
        }
        let input = try DumpReader(FileDescriptor.open(path, .readOnly)), restored = try RestoredFile(input, in: try PrivateFolder(in: folder.url), interruption: Interruption())
        #expect(try restored.handle.text("PRAGMA main.cache_size") == "-32768")
    }

    /// Nobody looks at the values of a copy, which has to have all of them.
    @Test func aCopyHasLongerValues() async throws {
        let path = try makeFile(folder, "CREATE TABLE t (a); INSERT INTO t VALUES (randomblob(30000000));")
        let session = try await open(path, .agent(readOnly: true), tuning: tuning(8))
        #expect(await message { _ = try await session.one("SELECT a FROM t") }.contains("SQLITE_TOOBIG"))
        for format in [DumpFormat.sql, .sqliteDatabase] {
            let output = DumpWriter(try makeOutput(folder, "copy"))
            _ = try await session.dump(DumpRequest(format: format), to: output) { _ in }
            #expect(output.bytes > 30_000_000)
        }
        #expect(await message { _ = try await session.one("SELECT \(Self.columns(10, of: 1_000_000))") } == Self.refusal)
    }

    /// The limit is of one connection: the database of the app itself, and the one of any framework, go on.
    @Test func otherThreadsHaveNoLimit() throws {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            defer { done.signal() }
            var handle: OpaquePointer?
            #expect(sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            #expect(csqlite_memory_limit(32 << 20) == 1 && csqlite_memory_used() > 0)
            #expect(sqlite3_exec(handle, "SELECT \(Self.columns(10, of: 10_000_000))", nil, nil, nil) == SQLITE_NOMEM)
            #expect(csqlite_memory_used() < 2 << 20 && csqlite_memory_refusal() == 1 && csqlite_memory_refusal() == 0)
            #expect(sqlite3_exec(handle, "SELECT \(Self.columns(2, of: 10_000_000))", nil, nil, nil) == SQLITE_OK)
            sqlite3_close_v2(handle)
            #expect(csqlite_memory_used() < 1 << 16)
        }
        thread.start()
        done.wait()
        var handle: OpaquePointer?
        defer { sqlite3_close_v2(handle) }
        #expect(sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "SELECT \(Self.columns(10, of: 10_000_000))", nil, nil, nil) == SQLITE_OK)
    }
}
