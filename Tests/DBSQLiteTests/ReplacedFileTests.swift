import DBCore
import Foundation
import Testing
@testable import DBSQLite

/// D11, APR-8: somebody who can only write in the folder of a database puts another one in its place, and asks for a request that is approved by the old name.
@Suite struct ReplacedFileTests {
    let folder: Folder
    let path: String
    /// The database of another app, that whoever asks cannot open.
    let secret: String

    init() throws {
        folder = try Folder()
        for name in ["project", "private"] { try FileManager.default.createDirectory(atPath: folder.path(name), withIntermediateDirectories: true) }
        path = try makeFile(folder, .shop, name: "project/dev.db")
        secret = try makeFile(folder, "CREATE TABLE messages (a); INSERT INTO messages VALUES ('private')", name: "private/dev.db")
    }

    enum Swap: CaseIterable {
        case file, folder, hardLink

        func make(_ path: String, _ secret: String) throws {
            let files = FileManager.default, parent = { (path: String) in (path as NSString).deletingLastPathComponent }
            switch self {
            case .file, .hardLink: try files.removeItem(atPath: path)
            case .folder: try files.removeItem(atPath: parent(path))
            }
            switch self {
            case .file: try files.createSymbolicLink(atPath: path, withDestinationPath: secret)
            case .folder: try files.createSymbolicLink(atPath: parent(path), withDestinationPath: parent(secret))
            case .hardLink: #expect(link(secret, path) == 0)
            }
        }
        var reason: String { self == .hardLink ? "The file has 2 names in the disk (hard links)" : "The path of the file goes through a link" }
    }

    @Test(arguments: Swap.allCases) func anAgentNeverReachesTheOtherFile(_ swap: Swap) async throws {
        let early = [try await open(path, .agent(readOnly: true)), try await open(path, .agent(readOnly: false))]
        try swap.make(path, secret)
        for isReadOnly in [true, false] {
            let text = await message { _ = try await open(path, .agent(readOnly: isReadOnly)).execute("DELETE FROM messages", options: ExecuteOptions()) }
            #expect(text.hasPrefix(swap.reason), "\(text)")
            // It says nothing about where the link goes.
            #expect(!text.contains("private/"))
        }
        for session in early { #expect(await message { _ = try await session.one("SELECT * FROM messages") }.hasPrefix(swap.reason)) }
        #expect(throws: DBError.self) { try SQLiteDriver.marked(SQLiteFile(path: path)) }
        #expect(try OtherApp(secret).values("messages", "a") == ["'private'"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path("private")) == ["dev.db"])
    }

    /// The copies and the restores of a person use these sessions too.
    @Test(arguments: [DumpFormat.sqliteDatabase, .sql]) func aCopyDoesNotFollowItEither(_ format: DumpFormat) async throws {
        let session = try await open(path, .agent(readOnly: true)), output = try makeOutput(folder, "copy")
        defer { try? output.close() }
        try Swap.file.make(path, secret)
        #expect(await message { _ = try await session.dump(DumpRequest(format: format), to: DumpWriter(output), progress: { _ in }) }.hasPrefix(Swap.file.reason))
        #expect(try Data(contentsOf: URL(filePath: folder.path("copy"))).isEmpty)
    }

    /// With the log of another database next to it, SQLite reads the rows of that one.
    @Test(arguments: ["-wal", "-shm", "-journal"]) func theFilesNextToItCountToo(_ suffix: String) async throws {
        let session = try await open(path, .agent(readOnly: true)), other = try folder.write(Data("x".utf8), to: "private/other")
        for makeLink in [{ (from: String, to: String) in symlink(from, to) }, { link($0, $1) }] {
            #expect(makeLink(other, path + suffix) == 0)
            #expect(await message { _ = try await open(path, .agent(readOnly: false)) }.hasPrefix("The file “\(suffix)” next to the database is a link"))
            #expect(await message { _ = try await session.one("SELECT 1") }.hasPrefix("The file “\(suffix)” next to the database is a link"))
            try FileManager.default.removeItem(atPath: path + suffix)
        }
        #expect(try await session.value("SELECT count(*) FROM customers") == .int(3))
    }

    /// Between the look at the path and the call that opens it.
    @Test func noticesAChangeWhileItOpens() throws {
        let found = try DatabaseFile(path), handle = try SQLiteHandle(path: found.path, role: .session(isReadOnly: true, isAgent: true))
        #expect(handle.isOpen(found))
        try Swap.file.make(path, secret)
        #expect(!handle.isOpen(found))
        #expect(throws: DBError.file(DatabaseFile.behindLink)) { try SQLiteHandle(path: found.path, role: .session(isReadOnly: true, isAgent: true)) }
        #expect(throws: DBError.file(DatabaseFile.behindLink)) { try SQLiteHandle(path: found.path, role: .copy) }
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.copyItem(atPath: secret, toPath: path)
        #expect(try !SQLiteHandle(path: found.path, role: .copy).isOpen(found))
    }

    @Test func theMarkIsOfTheFileAndNotOfItsPath() async throws {
        let plain = SQLiteFile(path: path, isImmutable: false), marked = try SQLiteDriver.marked(plain)
        #expect(marked.mark?.contains("/") == false && marked.path == path)
        func connect(_ file: SQLiteFile) async throws -> any DatabaseSession {
            try await SQLiteDriver.connect(config: ConnectionConfig(name: "Dev", engine: .sqlite, service: .file(file)), purpose: .agent(readOnly: false), connectTimeout: .seconds(1))
        }
        let session = try await connect(marked)
        _ = try await session.one("DELETE FROM orders WHERE id = 1")
        #expect(try SQLiteDriver.marked(plain) == marked)

        // A file that anybody can move there is not a link, and only this tells it.
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: secret, toPath: path)
        #expect(await message { _ = try await connect(marked) } == "Another file took the place of the database since this was approved. Nothing was read or changed.")
        #expect(await message { _ = try await session.one("DELETE FROM messages") }.hasPrefix("Another file took the place of the database"))
        #expect(try await connect(try SQLiteDriver.marked(plain)).value("SELECT count(*) FROM messages") == .int(1))
        #expect(try await connect(plain).value("SELECT count(*) FROM messages") == .int(1))
    }

    /// People have links, and see where they go.
    @Test func aPersonIsTold() async throws {
        let link = folder.path("project/link.db")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: secret)
        let result = try await open(link).one("SELECT a FROM messages"), real = try DatabaseFile(secret).path
        #expect(result.rows == [[.text("private")]] && result.notices == ["The path of the connection goes through a link. The file that is open is “\(real)”."])
        #expect(try await open(path).one("SELECT 1").notices.isEmpty)
    }
}
