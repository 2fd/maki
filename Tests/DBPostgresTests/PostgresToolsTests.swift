@testable import DBPostgres
import DBCore
import Darwin
import Foundation
import Testing

/// Finding the programs of PostgreSQL (DMP-5).
@Suite struct PostgresToolsTests {
    /// - Parameter places: Folder and version of a `pg_dump`.
    private func tools(_ places: [(folder: String, version: String)], searching folders: [String]) throws -> (TemporaryFolder, DBPostgres.PostgresTools) {
        let root = try TemporaryFolder()
        for place in places { try FakeTools.write("pg_dump", version: place.version, in: root, place.folder) }
        return (root, DBPostgres.PostgresTools(folders: folders.map { "\(root.path)/\($0)" }, temporaryFolder: root.path) { PairListener() })
    }

    @Test(arguments: [("13.4", "15.8"), ("15.2", "15.8"), ("16.0", "17.5"), ("18.1", "18.0"), ("9.6.3", "15.8")])
    func choosesTheOldestOneThatKnowsTheServer(server: String, expected: String) async throws {
        let (root, tools) = try tools([("opt/postgresql@17/bin", "17.5 (Homebrew)"), ("opt/postgresql@15/bin", "15.3"), ("app/15/bin", "15.8"), ("opt/postgresql/bin", "18.0")],
                                      searching: ["opt/postgresql*/bin", "app/*/bin", "missing/*/bin"])
        let found = try await tools.find(.dump, for: PostgresRelease(server))
        #expect(found.version == expected)
        #expect(found.path.hasPrefix(root.path))
    }

    @Test func choosesTheNewestOneWithoutAServer() async throws {
        let (root, tools) = try tools([("a", "9.6.24"), ("b", "17.5"), ("c", "18beta1")], searching: ["a", "b", "c"])
        #expect(try await tools.find(.dump, for: nil).version == "18beta1")
        withExtendedLifetime(root) {}
    }

    @Test func explainsHowToInstallThem() async throws {
        let (root, tools) = try tools([("a", "15.2")], searching: ["a"])
        defer { withExtendedLifetime(root) {} }
        #expect(await dbError { try await tools.find(.dump, for: PostgresRelease(17)) }
            == .unsupported("This needs pg_dump 17 or later, and the newest one on this Mac is 15.2. To install it, run “brew install postgresql@17” in Terminal."))
        let missing = await dbError { try await tools.find(.restore, for: PostgresRelease("9.6")) }
        #expect(missing?.localizedDescription.hasPrefix("pg_restore is not on this Mac") == true)
        // Homebrew has nothing older.
        #expect(missing?.localizedDescription.hasSuffix("run “brew install postgresql@15” in Terminal.") == true)
    }

    /// A dump needs nothing else than `pg_dump`, and the restore of an archive nothing else than a `pg_restore` that can read it.
    @Test func eachWayNeedsOnlyItsTool() async throws {
        let (root, tools) = try tools([], searching: ["a"]), archive = try root.file("archive", FakeArchive.shop.data)
        defer { try? archive.close() }
        let input = try DumpReader(archive)
        guard case .unavailable(let dump) = await tools.availability(), case .unavailable(let restore) = await PostgresArchive.availability(of: input, tools: tools) else {
            throw TestFailure("available")
        }
        #expect(dump.hasPrefix("pg_dump is not on this Mac") && dump.hasSuffix("run “brew install postgresql@17” in Terminal."))
        #expect(restore.hasPrefix("pg_restore is not on this Mac") && restore.hasSuffix("run “brew install postgresql@17” in Terminal."))
        try FakeTools.write("pg_restore", version: "16.4", in: root, "a")
        #expect(await PostgresArchive.availability(of: input, tools: tools)
            == .unavailable("This needs pg_restore 17 or later, and the newest one on this Mac is 16.4. To install it, run “brew install postgresql@17” in Terminal."))
        try FakeTools.write("pg_restore", version: "17.5", in: root, "a")
        #expect(await PostgresArchive.availability(of: input, tools: tools) == .available)
        guard case .unavailable = await tools.availability() else { throw TestFailure("available") }
        try FakeTools.write("pg_dump", version: "15.2", in: root, "a")
        #expect(await tools.availability() == .available)
    }

    @Test func ignoresWhatIsNotTheTool() async throws {
        let (root, tools) = try tools([("good", "17.5")], searching: ["good", "other", "broken", "silent", "text", "loop"])
        try root.write("other/pg_dump", Data("#!/bin/sh\necho 'pg_dump (EnterpriseDB) 18.1'\n".utf8), isExecutable: true)
        try root.write("broken/pg_dump", Data("#!/bin/sh\necho 'pg_dump (PostgreSQL) 18.1'; exit 1\n".utf8), isExecutable: true)
        try root.write("silent/pg_dump", Data("#!/bin/sh\n".utf8), isExecutable: true)
        try root.write("text/pg_dump", Data("pg_dump (PostgreSQL) 18.1".utf8))
        try root.write("loop/pg_dump", Data("#!/bin/sh\nyes 'pg_dump (PostgreSQL)' | head -c 1000000\n".utf8), isExecutable: true)
        #expect(try await tools.find(.dump, for: nil).version == "17.5")
    }

    /// `/opt/homebrew/bin` has links to the programs of `/opt/homebrew/opt`.
    @Test func runsEachProgramOnce() async throws {
        let (root, tools) = try tools([("real", "17.5")], searching: ["real", "link"])
        try root.write("real/pg_dump", Data("#!/bin/sh\necho x >> \"\(root.path)/runs\"; echo 'pg_dump (PostgreSQL) 17.5'\n".utf8), isExecutable: true)
        try FileManager.default.createSymbolicLink(atPath: "\(root.path)/link", withDestinationPath: "\(root.path)/real")
        _ = try await tools.find(.dump, for: nil)
        #expect(root.text("runs") == "x\n")
    }

    @Test func neverSearchesInRelativeFolders() async throws {
        let tools = DBPostgres.PostgresTools(folders: ["bin", "", "./bin", "~/bin"], temporaryFolder: "/") { PairListener() }
        #expect(await dbError { try await tools.find(.dump, for: nil) }?.isUnsupported == true)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/opt/postgresql@17/bin/pg_dump"), "PostgreSQL 17 is not installed"))
    func findsTheOnesOfHomebrew() async throws {
        let tools = DBPostgres.PostgresTools()
        #expect(await tools.availability() == .available)
        #expect(try await tools.find(.dump, for: PostgresRelease(17)).release == PostgresRelease(17))
    }

    @Test(arguments: [("17.5", "17"), ("9.6.24", "9.6"), ("18beta1", "18"), ("16.2 (Debian 16.2-1.pgdg120+2)", "16"), ("11.2-YB-2.20", "11"), ("10", "10")])
    func readsReleases(text: String, expected: String) { #expect(PostgresRelease(text)?.description == expected) }

    @Test(arguments: ["", "x", "0", "-1", "99999999999999999999.1", ".", "beta"])
    func refusesWhatIsNotARelease(text: String) { #expect(PostgresRelease(text) == nil) }

    // MARK: The socket

    /// In a sandbox where nobody can listen, it must fail without leaving anything behind.
    @Test func theSocketIsOnlyForTheUser() async throws {
        let folder = try TemporaryFolder()
        // Short enough for a socket, unlike most temporary folders of tests.
        let root = "\(folder.path)/s"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        guard let listener = try? UnixToolListener(in: root) else {
            #expect(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
            return
        }
        var status = stat()
        #expect(stat(listener.host, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: listener.host) == [".s.PGSQL.\(listener.port)"])
        listener.close()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
    }

    @Test func refusesAFolderThatIsTooLongForASocket() throws {
        let folder = try TemporaryFolder()
        let root = "\(folder.path)/\(String(repeating: "x", count: 90))"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        #expect(throws: DBError.connection("The path of the temporary folder is too long for a socket: \(root)")) { try UnixToolListener(in: root) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
        #expect(UnixToolListener.temporaryFolder.utf8.count + "/dbq.XXXXXX/.s.PGSQL.5432".utf8.count <= UnixToolListener.maximumPath)
    }

    /// A program in a sandbox can write in the temporary folder, and take the place of the socket.
    @Test func prefersTheFolderOfTheApp() throws {
        let root = try TemporaryFolder()
        #expect(UnixToolListener.privateFolder(root.path) == root.path)
        #expect(UnixToolListener.privateFolder(root.path + "/") == root.path)
        // Before the app makes it, with a long name, and when others could write in it.
        #expect(UnixToolListener.privateFolder("\(root.path)/none") == UnixToolListener.temporaryFolder)
        let long = "\(root.path)/\(String(repeating: "x", count: 60))"
        try FileManager.default.createDirectory(atPath: long, withIntermediateDirectories: true)
        #expect(UnixToolListener.privateFolder(long) == UnixToolListener.temporaryFolder)
        #expect(chmod(root.path, 0o777) == 0)
        #expect(UnixToolListener.privateFolder(root.path) == UnixToolListener.temporaryFolder)
    }

    /// A second close would hit whatever has the number by then: a connection, or something that the kernel protects by killing the app.
    @Test func aSocketThatFailsClosesNothingElse() async throws {
        let folder = try TemporaryFolder(), root = "\(folder.path)/\(String(repeating: "x", count: 90))"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let failing = Task.detached { for _ in 0..<5000 { _ = try? UnixToolListener(in: root) } }
        let watching = Task.detached {
            var lost = 0
            for _ in 0..<200_000 where close(dup(STDERR_FILENO)) != 0 { lost += 1 }
            return lost
        }
        await failing.value
        #expect(await watching.value == 0)
    }

    @Test func theKernelSaysWhoIsAtTheOtherEnd() async throws {
        var (client, server): (LocalSocket?, LocalSocket) = try PairListener.pair()
        #expect(server.peer == getpid())
        try await client?.write(Data("last words".utf8))
        client = nil
        #expect(try await server.read() == Data("last words".utf8))
        #expect(try await server.read().isEmpty)
        await #expect(throws: DBError.self) { try await server.write(Data(count: 1 << 22)) }
    }
}
