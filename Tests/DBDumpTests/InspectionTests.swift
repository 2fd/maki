import DBCore
import Foundation
import System
import Testing
@testable import DBDump
@testable import DBPostgres

/// What a file is, by what it has inside, and what the user reads about the ones that cannot be restored.
@Suite(.timeLimit(.minutes(1))) struct InspectionTests {
    private let service = DumpService.test(StubSessions())

    private func inspect(_ content: Data) async throws -> DumpInspection { try await service.inspect(try ScratchFile(content)) }

    // MARK: Formats

    @Test func readsSQLOfEachEngine() async throws {
        let postgres = try await inspect(Data(Samples.postgres.utf8))
        #expect(postgres.format == .sql && postgres.engine == .postgres && postgres.source == "PostgreSQL 16.2" && postgres.objects == ["public.users"] && !postgres.isDestructive)
        let mysql = try await inspect(Data(Samples.mysql.utf8))
        #expect(mysql.format == .sql && mysql.engine == .mysql && mysql.source == "MySQL 8.4.0" && mysql.database == "shop" && mysql.objects == ["users"] && mysql.isDestructive)
    }

    @Test func readsTheOtherFormats() async throws {
        let redis = try await inspect(Data(Samples.redis.utf8))
        #expect(redis.format == .redisKeys && redis.engine == .redis && redis.items == 1 && redis.source == "Redis 7.4.0")
        let mongo = try await inspect(Samples.mongo())
        #expect(mongo.format == .mongoArchive && mongo.engine == .mongodb && mongo.database == "shop" && mongo.objects == ["users"])
    }

    /// With tools of a test, because the real ones may not be in this Mac.
    @Test func readsAnArchiveOfPostgres() async throws {
        let folder = try ScratchFolder()
        try folder.add(tool: "pg_restore", version: "17.5", script: """
            case "$*" in
            *--list*) printf ';     dbname: shop\\n;     Dumped from database version: 17.2\\n5; 0 1 TABLE DATA public users ana\\n';;
            *) echo 'DROP TABLE public.users; CREATE TABLE public.users (id integer);';;
            esac
            """)
        let inspection = try await DumpService.test(StubSessions(), tools: folder.tools).inspect(try ScratchFile(Samples.archive))
        #expect(inspection == DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.2", database: "shop", objects: ["public.users"], isDestructive: true,
                                             replacement: "Drops and creates again 1 table."))
    }

    @Test func saysHowToGetTheToolsOfAnArchive() async throws {
        let folder = try ScratchFolder(), file = try ScratchFile(Samples.archive)
        let error = try await failure { try await DumpService.test(StubSessions(), tools: folder.tools).inspect(file) }
        #expect(error.localizedDescription.contains("pg_restore is not on this Mac") && error.localizedDescription.contains("brew install postgresql@"))
    }

    /// The first bytes of the file say what release can read it, so the tool does not even open one that it does not know.
    @Test func saysThatTheToolIsTooOldForAnArchive() async throws {
        let folder = try ScratchFolder(), service = DumpService.test(StubSessions(), tools: folder.tools), file = try ScratchFile(Samples.archive)
        try folder.add(tool: "pg_restore", version: "16.4", script: "touch \"$0.ran\"")
        let reason = "This needs pg_restore 17 or later, and the newest one on this Mac is 16.4. To install it, run “brew install postgresql@17” in Terminal."
        #expect(try await failure { try await service.inspect(file) } == .unsupported(reason))
        #expect(try await failure { try await service.restore(file, into: makeConfig(.postgres)) } == .unsupported(reason))
        #expect(!FileManager.default.fileExists(atPath: "\(folder.path)/pg_restore.ran"))
    }

    /// One that this app does not know either. Only the tool can say it.
    @Test func saysThatAnArchiveIsNewerThanEveryTool() async throws {
        let folder = try ScratchFolder(), file = try ScratchFile(Samples.archive.prefix(6) + [99] + Samples.archive.dropFirst(7))
        try folder.add(tool: "pg_restore", version: "17.5", script: "echo 'pg_restore: error: unsupported version (1.99) in file header' >&2; exit 1")
        #expect(try await failure { try await DumpService.test(StubSessions(), tools: folder.tools).inspect(file) }
            == .unsupported("The archive was written by a pg_dump newer than 17.5, the version of pg_restore on this Mac. Install a newer PostgreSQL."))
    }

    /// Whoever inspects a file restores it later from the same descriptor.
    @Test func leavesThePositionOfTheFile() async throws {
        for content in [Data(Samples.postgres.utf8), Data(Samples.redis.utf8), try Samples.mongo(), Samples.archive, Data([0x1F, 0x8B, 0, 0])] {
            let file = try ScratchFile(content)
            try file.descriptor.seek(offset: 3, from: .start)
            _ = try? await service.inspect(file)
            #expect(try file.position == 3)
        }
    }

    @Test func warnsAboutAFileThatIsNotADump() async throws {
        let inspection = try await inspect(Data("CREATE FUNCTION f() RETURNS integer LANGUAGE sql AS $$ SELECT 1 $$;".utf8))
        #expect(inspection.objects.isEmpty && inspection.warnings.contains { $0.contains("does not create or fill any table") })
        #expect(try await !inspect(Data(Samples.postgres.utf8)).warnings.contains { $0.contains("does not create or fill any table") })
    }

    // MARK: Files that are something else

    private static let foreign: [(content: Data, words: [String])] = [
        (Data([0x1F, 0x8B, 8, 0]), ["gzip", "gunzip"]), (Data("BZh91AY".utf8), ["bzip2", "bunzip2"]), (Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0]), ["xz", "unxz"]),
        (Data([0x28, 0xB5, 0x2F, 0xFD, 4]), ["Zstandard", "zstd -d"]), (Data([0x04, 0x22, 0x4D, 0x18]), ["LZ4"]), (Data([0x50, 0x4B, 3, 4]), ["zip"]),
        (Samples.tar(of: "toc.dat"), ["tar format of pg_dump", "--format=custom"]), (Samples.tar(of: "shop.sql"), ["tar archive", "tar -xf"]),
        (Data("REDIS0011\u{FA}\tredis-ver".utf8), ["snapshot of a Redis server"]), (Data("SQLite format 3\0".utf8), ["SQLite"]),
        (Data([0x16, 0, 0, 0, 0x02]) + Data("name\0".utf8) + Data([4, 0, 0, 0, 0x61, 0x6E, 0x61, 0, 0, 0, 0, 0]), ["collection", "mongodump --archive"]),
        (Data([0, 1, 2, 3, 4, 5, 6, 7]), ["not a dump"]), (Data("\n [{\"a\": 1}]".utf8), ["JSON"]), (Data(#"{"options":{},"indexes":[]}"#.utf8), ["JSON"]),
        (Data("\u{FEFF}<?xml version=\"1.0\"?>".utf8), ["XML"]), (Data([0xFF, 0xFE]) + Data("-\0-\0".utf8), ["UTF-16", "UTF-8"]), (Data(), ["empty"]),
        // `toc.dat` of a dump in a folder.
        (Data("PGDMP".utf8) + Data([1, 16, 0, 4, 8, 3]), ["Only the custom format"]), (Data("PGDMP".utf8), ["cut"]),
        (Data([0x6D, 0xE2, 0x99, 0x81]), ["cut"]), (Data(#"{"format":"redisdump","version":1,"product":"Redis""#.utf8), []),
    ]

    @Test(arguments: foreign.indices) func explainsWhatAFileIs(index: Int) async throws {
        let (content, words) = Self.foreign[index]
        let message = try await failure { try await inspect(content) }.localizedDescription
        for word in words { #expect(message.contains(word), "\(message)") }
        #expect(message.hasSuffix(".") && !message.contains("/dbdump-"))
    }

    @Test func explainsAFolderAndAPipe() async throws {
        let folder = try ScratchFolder(), directory = try FileDescriptor.open(FilePath(folder.path), .readOnly)
        defer { try? directory.close() }
        let message = try await failure { try await service.inspect(directory) }.localizedDescription
        #expect(message.contains("folder") && message.contains("--format=custom") && message.contains("--archive"))
        let (reading, writing) = try FileDescriptor.pipe()
        defer { try? reading.close(); try? writing.close() }
        #expect(try await failure { try await service.inspect(reading) } == .file("It is not a regular file."))
        #expect(try await failure { try await service.inspect(FileDescriptor(rawValue: 9_999)) } == .file("It is not a regular file."))
    }

    /// A sign inside the data of a file means nothing.
    @Test(arguments: ["REDIS is a table;", "-- PK\u{3}\u{4}\nCREATE TABLE a (b int);", "INSERT INTO a VALUES ('{\"a\": 1}', '<b>', 'PGDMP');", "/* [ */ SELECT 1;", ""])
    func takesTheRestAsSQL(text: String) throws {
        #expect(ForeignFile.explanation(for: Data(text.utf8)) == nil)
    }

    // MARK: Files that nobody can restore

    @Test func refusesAFileWithCommandsOfTheClients() async throws {
        let lines = (0..<8).map { "\\! echo \($0)\n\\i file\($0).sql\n" }.joined()
        let error = try await failure { try await inspect(Data((Samples.postgres + lines).utf8)) }
        let message = error.localizedDescription
        guard case .unsupported = error else { return #expect(Bool(false), "\(error)") }
        #expect(message.contains("\\! is a command for psql") && message.hasSuffix("The file cannot be restored."))
        #expect(message.split(separator: "\n").count <= 7)
    }

    /// One of the two readings may be wrong, so the user decides with the warning.
    @Test func warnsWhenTheEngineIsNotKnown() async throws {
        let inspection = try await inspect(Data("CREATE TABLE a (b int);\n\\! ls\n".utf8))
        #expect(inspection.engine == nil && inspection.warnings.contains { $0.contains("is a command for psql or mysql") })
    }

    @Test func cancelling() async throws {
        let file = try ScratchFile(Data(Samples.postgres.utf8) + Data(repeating: UInt8(ascii: "\n"), count: 1 << 24))
        let inspecting = Task { [service] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.inspect(file)
        }
        #expect(try await failure { try await inspecting.value } == .cancelled)
    }
}
