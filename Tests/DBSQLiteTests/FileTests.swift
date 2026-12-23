import DBCore
import Foundation
import Testing
@testable import DBSQLite

@Suite struct FileTests {
    let folder: Folder
    init() throws { folder = try Folder() }

    @Test func neverMakesAFile() async throws {
        let path = folder.path("missing.db")
        for purpose in [SessionPurpose.agent(readOnly: true), .interactive(readOnly: false)] {
            #expect(await message { _ = try await open(path, purpose) } == "The file does not exist: \(path). This app never makes one.")
        }
        #expect(folder.names.isEmpty)
    }

    @Test(arguments: ["", "notes.db", "file:/tmp/notes.db", ":memory:", "/tmp/a\0b.db"]) func refusesWhatIsNotAnAbsolutePath(_ path: String) async {
        #expect(await message { _ = try await open(path) } == "The path of the file is not valid.")
    }

    @Test func refusesWhatIsNotAFile() async throws {
        #expect(await message { _ = try await open(folder.path("")) } == "It is a folder, not a database file.")
        // Opening it would wait for somebody that writes.
        #expect(mkfifo(folder.path("pipe"), 0o600) == 0)
        #expect(await message { _ = try await open(folder.path("pipe")) } == "It is not a regular file.")
    }

    @Test func refusesTheFilesOfTheApp() async throws {
        let support = AppIdentity.supportDirectory.path(percentEncoded: false)
        #expect(throws: DBError.self) { try DatabaseFile(support + "history.sqlite") }
    }

    /// The names that SQLite could take for a URI.
    @Test(arguments: ["a b.db", "100%.db", "what?mode=memory.db", "x#y.db", "ñandú 😀.db", "%41.db", "file:x.db"]) func opensAnyName(_ name: String) async throws {
        let path = try makeFile(folder, .shop, name: "plain.db")
        try FileManager.default.moveItem(atPath: path, toPath: folder.path(name))
        for isImmutable in [false, true] {
            #expect(try await open(folder.path(name), .agent(readOnly: true), isImmutable: isImmutable).value("SELECT count(*) FROM customers") == .int(3))
        }
        #expect(folder.names.count == 1)
    }

    @Test func followsASymbolicLinkToTheLogsOfTheFile() async throws {
        let path = try makeFile(folder, .shop)
        let link = folder.path("link.db")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        let other = try OtherApp(path, "PRAGMA journal_mode = WAL; DELETE FROM orders")
        #expect(try await open(link, .interactive(readOnly: true)).value("SELECT count(*) FROM orders") == .int(0))
        #expect(!folder.names.contains { $0.hasPrefix("link.db-") })
        withExtendedLifetime(other) {}
    }

    @Test func anEmptyFileIsAnEmptyDatabase() async throws {
        let path = try folder.write(Data(), to: "empty.db")
        #expect(try await open(path, .agent(readOnly: true)).listObjects(schema: nil).isEmpty)
        _ = try await open(path).one("CREATE TABLE t (a)")
        #expect(try await open(path).listObjects(schema: nil).count == 1)
    }

    // MARK: Files that cannot be read (LITE-4)

    @Test func explainsAnEncryptedFile() async throws {
        let random = Data((0..<8192).map { _ in UInt8.random(in: 0...255) })
        for data in [random, Data("id,name\n1,Ada\n".utf8), Data(repeating: 0x41, count: 5000)] {
            let path = try folder.write(data, to: "secret.db")
            #expect(await message { _ = try await open(path, .agent(readOnly: true)) } == "The file is encrypted, or it is not a SQLite database. This app does not open encrypted files.")
        }
        // The start of the file stays readable with some settings of SQLCipher.
        var data = try Data(contentsOf: URL(filePath: try makeFile(folder, .shop)))
        data.replaceSubrange(16..<8192, with: random.prefix(8176))
        let path = try folder.write(data, to: "half.db")
        let text = await message { _ = try await open(path) }
        #expect(text.contains("encrypted or damaged") || text.hasPrefix("The database file is damaged"), "\(text)")
    }

    @Test func explainsADamagedFile() async throws {
        let path = try makeFile(folder, .shop + "INSERT INTO customers (name) SELECT hex(randomblob(500)) FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) SELECT i FROM n);")
        var data = try Data(contentsOf: URL(filePath: path))
        data.replaceSubrange(8192..<(data.count - 8192), with: Data(repeating: 0xA5, count: data.count - 16384))
        let damaged = try folder.write(data, to: "damaged.db")
        let session = try await open(damaged, .agent(readOnly: true))
        #expect(await message { _ = try await session.one("SELECT * FROM customers") }.hasPrefix("The database file is damaged: "))
    }

    /// Every byte of a small file, one after another: it never crashes nor hangs.
    @Test func survivesDamageAnywhere() async throws {
        let path = try makeFile(folder, "PRAGMA page_size = 512; CREATE TABLE t (a PRIMARY KEY, b); INSERT INTO t VALUES (1, 'x'), (2, zeroblob(900)); CREATE VIEW v AS SELECT a FROM t;")
        let good = try Data(contentsOf: URL(filePath: path))
        var opened = 0
        for _ in 0..<300 {
            var data = good
            for _ in 0..<Int.random(in: 1...8) { data[Int.random(in: 16..<data.count)] = UInt8.random(in: 0...255) }
            let damaged = try folder.write(data, to: "damaged.db")
            guard let session = try? await open(damaged, .agent(readOnly: true)) else { continue }
            opened += 1
            _ = try? await session.one("SELECT * FROM t ORDER BY b", rowLimit: 1000, timeout: .seconds(2))
            for object in (try? await session.listObjects(schema: nil)) ?? [] { _ = try? await session.describe(object.ref) }
        }
        #expect(opened > 0)
    }

    /// Each view and each parenthesis takes stack. A thread of the pool does not have enough for these.
    @Test func hostileNestingDoesNotCrash() async throws {
        let views = (1...3000).map { "CREATE VIEW v\($0) AS SELECT * FROM v\($0 - 1);" }.joined()
        let path = try makeFile(folder, "BEGIN; CREATE TABLE v0 (a); \(views) COMMIT;")
        let session = try await open(path, .agent(readOnly: true))
        for depth in [100, 900, 999, 3000] {
            _ = try? await session.one("SELECT * FROM v\(depth)")
            _ = try? await session.one("SELECT " + String(repeating: "abs(", count: depth) + "1" + String(repeating: ")", count: depth))
            _ = try? await session.one(String(repeating: "SELECT * FROM (", count: depth) + "SELECT 1" + String(repeating: ")", count: depth))
            _ = try? await session.one("SELECT json('" + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "')")
        }
        #expect(try await session.value("SELECT count(*) FROM sqlite_schema") == .int(3001))
    }

    // MARK: What people should know (LITE-3)

    @Test func warnsAboutHardLinks() async throws {
        let path = try makeFile(folder, .shop)
        #expect(try await open(path).one("SELECT 1").notices.isEmpty)
        #expect(link(path, folder.path("other.db")) == 0)
        let session = try await open(path)
        let notices = try await session.one("SELECT 1").notices
        #expect(notices.count == 1 && notices[0].hasPrefix("The file has 2 names in the disk (hard links)."))
        // Once is enough.
        #expect(try await session.one("SELECT 1").notices.isEmpty)
    }

    @Test func opensAgainAFileThatWasReplaced() async throws {
        let path = try makeFile(folder, .shop)
        let session = try await open(path), agent = try await open(path, .agent(readOnly: true))
        try FileManager.default.removeItem(atPath: path)
        #expect(await message { _ = try await session.one("SELECT 1") }.hasPrefix("The file does not exist"))
        _ = try makeFile(folder, "CREATE TABLE fresh (a)")
        let result = try await session.one("SELECT name FROM sqlite_schema")
        #expect(result.rows == [[.text("fresh")]])
        #expect(result.notices == ["Another file took the place of the database, so it was opened again."])
        #expect(await message { _ = try await agent.one("SELECT 1") } == "Another file took the place of the database while it was open.")

        _ = try await session.one("BEGIN; INSERT INTO fresh VALUES (1)")
        try FileManager.default.removeItem(atPath: path)
        _ = try makeFile(folder, .shop)
        // What was in the transaction is gone, and nothing runs as if it were not.
        #expect(await message { _ = try await session.one("COMMIT") }.contains("the open transaction was lost"))
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
    }

    @Test func saysThatItCannotWrite() async throws {
        let path = try makeFile(folder, .shop)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path)
        let session = try await open(path)
        #expect(try await session.one("SELECT 1").notices == ["The file can only be read: its permissions do not let this user write in it."])
        #expect(await message { _ = try await session.one("DELETE FROM customers") } == "The file can only be read here. Nothing was changed.")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        #expect(await message { _ = try await open(path) } == DatabaseFile.notAllowed)
    }

    /// The log of a WAL file needs an index next to it, and a folder can forbid new files.
    @Test func explainsAWalFileInAFolderThatIsOnlyForReading() async throws {
        let path = try makeFile(folder, .shop + "PRAGMA journal_mode = WAL;")
        #expect(folder.names == ["shop.db"])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path(""))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path("")) }
        #expect(await message { _ = try await open(path, .agent(readOnly: true)) }.hasPrefix("The database keeps its changes in a log (WAL)"))
        #expect(try await open(path, .agent(readOnly: true), isImmutable: true).value("SELECT count(*) FROM customers") == .int(3))
    }

    /// The SQLite of macOS does not read a file like this by itself, and it is how every app leaves its database.
    @Test func readsAWalFileWithoutItsLogAndSaysWhatItLeaves() async throws {
        let path = try makeFile(folder, .shop + "PRAGMA journal_mode = WAL;"), before = try Data(contentsOf: URL(filePath: path))
        #expect(folder.names == ["shop.db"])
        let session = try await open(path, .agent(readOnly: true))
        let result = try await session.one("SELECT count(*) FROM customers")
        #expect(result.rows == [[.int(3)]] && result.notices.first?.hasPrefix("The database uses a log (WAL).") == true)
        // The app that owns it goes on as always, and is seen.
        let other = try OtherApp(path, "DELETE FROM customers WHERE id = 1")
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(2))
        #expect(try await open(path, .agent(readOnly: true)).one("SELECT 1").notices.isEmpty)
        await session.close()
        #expect(try Data(contentsOf: URL(filePath: path)) == before)
        withExtendedLifetime(other) {}
    }

    @Test func immutableDoesNotShowTheLogAndSaysIt() async throws {
        let path = try makeFile(folder, .shop)
        let other = try OtherApp(path, "PRAGMA journal_mode = WAL; DELETE FROM customers")
        let session = try await open(path, isImmutable: true)
        let result = try await session.one("SELECT count(*) FROM customers")
        #expect(result.rows == [[.int(3)]] && result.notices.contains { $0.hasPrefix("The file is open as immutable, and it has changes in a log") })
        await #expect(throws: DBError.self) { try await session.one("DELETE FROM customers") }
        withExtendedLifetime(other) {}
    }

    /// An app that stopped in the middle of a change. Only somebody that writes can repair it.
    @Test func explainsAFileThatWasLeftHalfWritten() async throws {
        let path = try makeFile(folder, .shop)
        let other = try OtherApp(path)
        try other.run("PRAGMA cache_size = 1; PRAGMA cache_spill = 1; BEGIN IMMEDIATE; UPDATE customers SET name = 'broken'; "
            + "CREATE TABLE big (a); INSERT INTO big SELECT randomblob(3000) FROM (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100) SELECT i FROM n)")
        for name in ["shop.db", "shop.db-journal"] { try FileManager.default.copyItem(atPath: folder.path(name), toPath: folder.path("crashed-" + name)) }
        try FileManager.default.moveItem(atPath: folder.path("crashed-shop.db"), toPath: folder.path("half.db"))
        try FileManager.default.moveItem(atPath: folder.path("crashed-shop.db-journal"), toPath: folder.path("half.db-journal"))
        #expect(await message { _ = try await open(folder.path("half.db"), .agent(readOnly: true)) }.hasPrefix("An app stopped in the middle of a change"))
        #expect(try await open(folder.path("half.db")).value("SELECT name FROM customers WHERE id = 1") == .text("Ada"))
        #expect(try await open(folder.path("half.db"), .agent(readOnly: true)).value("SELECT name FROM customers WHERE id = 1") == .text("Ada"))
    }
}
