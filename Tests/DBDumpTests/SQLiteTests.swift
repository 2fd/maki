import DBCore
import Foundation
import System
import Testing
@testable import DBDump
@testable import DBSQLite

/// Database files and SQL of SQLite, for the files of this Mac, D1 and Turso (DMP-14, DMP-15), and what BigQuery answers.
@Suite(.timeLimit(.minutes(1))) struct SQLiteTests {
    private let folder: SQLiteFolder
    private let service: DumpService

    init() throws {
        folder = try SQLiteFolder()
        service = .test(SQLiteSessions(folder: folder), free: 1 << 30, folder: folder.url)
        try folder.run(SQLiteFolder.shop, in: "shop.db")
    }

    private static let d1 = ConnectionConfig(name: "Edge", engine: .sqlite, password: "token", service: .d1(D1Database(accountID: "a", databaseID: "b")))
    private static let turso = ConnectionConfig(name: "Bookings", engine: .sqlite, hosts: [HostPort(host: "b.turso.io", port: 443)], password: "token", service: .libSQL)
    private static let bigQuery = ConnectionConfig(name: "Sales", engine: .bigquery, service: .bigQuery(BigQueryProject(project: "p")))

    // MARK: What a file is

    @Test func readsADatabaseFile() async throws {
        let file = try ScratchFile(try folder.content(of: "shop.db"))
        try file.descriptor.seek(offset: 3, from: .start)
        let inspection = try await service.inspect(file)
        #expect(inspection.format == .sqliteDatabase && inspection.engine == .sqlite && inspection.objects == ["users", "names"] && inspection.isDestructive && inspection.canReplace)
        #expect(inspection.source?.hasPrefix("SQLite 3.") == true)
        #expect(inspection.warnings.first?.contains("Everything in the database is replaced") == true)
        // Its private copy is gone.
        #expect(try file.position == 3 && folder.names == ["shop.db"])
    }

    @Test func explainsAFileThatOnlyStartsAsADatabase() async throws {
        let whole = try folder.content(of: "shop.db")
        for content in [Data("SQLite format 3\0".utf8), whole.prefix(100), whole.prefix(100) + Data(repeating: 0xA5, count: 8092)] {
            guard case .file(let reason) = try await failure({ try await service.inspect(try ScratchFile(content)) }) else { return #expect(Bool(false)) }
            #expect(!reason.contains(folder.folder.path), "\(reason)")
        }
        #expect(try folder.names == ["shop.db"])
    }

    /// Only the header of a log, which says nothing by itself.
    @Test(arguments: [[0x37, 0x7F, 0x06, 0x82, 0, 0x2D], [0xD9, 0xD5, 0x05, 0xF9, 0x20, 0xA1, 0x63, 0xD7, 0]] as [[UInt8]]) func explainsTheOtherFilesOfADatabase(head: [UInt8]) async throws {
        let message = try await failure { try await service.inspect(try ScratchFile(Data(head))) }.localizedDescription
        #expect(message.hasPrefix("It is a part of a database of SQLite"))
    }

    /// What `sqlite3 file .dump` writes.
    private static let script = """
        PRAGMA foreign_keys=OFF;
        BEGIN TRANSACTION;
        CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT);
        INSERT INTO users VALUES(1,'it''s; fine');
        CREATE TRIGGER t AFTER INSERT ON users BEGIN UPDATE users SET name = 'x;y'; END;
        COMMIT;
        """

    @Test func readsTheSQLOfSQLite() async throws {
        let inspection = try await service.inspect(try ScratchFile(Self.script))
        #expect(inspection.format == .sql && inspection.engine == .sqlite && inspection.objects == ["users"] && !inspection.isDestructive)
    }

    /// Somebody who can only write in the folder of the database puts a link to another one there. A copy and a restore are approved by the old name.
    @Test func doesNotFollowALinkInThePlaceOfTheDatabase() async throws {
        let config = folder.config("shop.db"), output = try ScratchFile(""), input = try ScratchFile("DROP TABLE secret;")
        try folder.run("CREATE TABLE secret (a); INSERT INTO secret VALUES (1)", in: "other.db")
        try FileManager.default.removeItem(atPath: folder.path("shop.db"))
        try FileManager.default.createSymbolicLink(atPath: folder.path("shop.db"), withDestinationPath: folder.path("other.db"))
        for format in [DumpFormat.sqliteDatabase, .sql] {
            let error = try await failure { try await service.dump(DumpRequest(format: format), of: config, to: output.descriptor, progress: { _ in }) }
            #expect(error == .file(DatabaseFile.behindLink))
        }
        let restore = try await failure { try await service.restore(input.descriptor, into: config, options: RestoreOptions(), progress: { _ in }) }
        #expect(restore == .file(DatabaseFile.behindLink))
        #expect(try folder.run("SELECT a FROM secret", in: "other.db") == ["1"] && output.position == 0)
    }

    // MARK: Where it can go

    @Test func eachPlaceHasItsFormats() async throws {
        let file = folder.config("shop.db")
        for format in [DumpFormat.sqliteDatabase, .sql] { #expect(await service.availability(of: format, for: file) == .available) }
        for config in [Self.d1, Self.turso] { #expect(await service.availability(of: .sql, for: config) == .available) }
        #expect(await service.availability(of: .sqliteDatabase, for: Self.d1) == .unavailable("Cloudflare D1 has no dumps in this format, but in SQL."))
        #expect(await service.availability(of: .sqliteDatabase, for: Self.turso) == .unavailable("Turso has no dumps in this format, but in SQL."))
        #expect(await service.availability(of: .redisKeys, for: file) == .unavailable("SQLite has no dumps in this format, but in a database file or SQL."))
    }

    @Test func aDatabaseFileOnlyGoesToAnotherFile() async throws {
        let sessions = StubSessions(), stubbed = DumpService.test(sessions, folder: folder.url), file = try ScratchFile(try folder.content(of: "shop.db"))
        for (config, name) in [(Self.d1, "Cloudflare D1"), (Self.turso, "Turso")] {
            let message = try await failure { try await stubbed.restore(file, into: config) }.localizedDescription
            #expect(message.contains("\(name) only takes SQL") && message.contains(".dump") && message.hasSuffix("Nothing was restored."))
        }
        #expect(try await failure { try await stubbed.restore(file, into: makeConfig(.mysql)) } == .unsupported("The file is a database of SQLite, and this connection is to MySQL. Nothing was restored."))
        #expect(try await failure { try await stubbed.restore(try ScratchFile(Self.script), into: makeConfig(.postgres)) }
            == .unsupported("The file is a dump of SQLite, and this connection is to PostgreSQL. Nothing was restored."))
        #expect(try await failure { try await stubbed.restore(try ScratchFile(Samples.mysql), into: Self.d1) } == .unsupported("The file is a dump of MySQL, and this connection is to Cloudflare D1. Nothing was restored."))
        #expect(sessions.log.configs.isEmpty)
    }

    /// The driver of each service gets a file that was checked with the rules of SQLite.
    @Test(arguments: [d1, turso]) func theServicesGetSQL(config: ConnectionConfig) async throws {
        let report = DumpReport(objects: 1, items: 1, bytes: 4)
        let sessions = StubSessions { work in
            switch work {
            case .dump(let request, let output, _):
                #expect(request.format == .sql)
                try output.write("sql;")
            case .restore(let inspection, _, _, _): #expect(inspection.format == .sql && inspection.engine == .sqlite && inspection.objects == ["users"])
            }
            return report
        }
        let stubbed = DumpService.test(sessions, folder: folder.url), file = try ScratchFile()
        #expect(try await stubbed.dump(DumpRequest(format: .sql), of: config, to: file) == report)
        #expect(try file.text == "sql;")
        #expect(try await stubbed.restore(try ScratchFile(Self.script), into: config) == report)
        // Without a mark of its origin, it is read as this server does.
        #expect(try await stubbed.restore(try ScratchFile("CREATE TABLE users (id INTEGER);"), into: config) == report)
        #expect(sessions.log.purposes == [.agent(readOnly: true), .agent(readOnly: false), .agent(readOnly: false)] && sessions.log.closes == 3)
        let refused = try await failure { try await stubbed.restore(try ScratchFile("PRAGMA foreign_keys=OFF;\nATTACH '/etc/x.db' AS other;\nCREATE TABLE users (id);"), into: config) }
        #expect(refused.localizedDescription.hasSuffix("The file cannot be restored.") && sessions.log.works == 3, "\(refused)")
    }

    // MARK: The whole way

    @Test(arguments: [DumpFormat.sqliteDatabase, .sql]) func aFileGoesToAnotherOne(format: DumpFormat) async throws {
        let rows = try folder.run(SQLiteFolder.rows, in: "shop.db"), file = try ScratchFile(), original = try folder.content(of: "shop.db")
        let dumped = try await service.dump(DumpRequest(format: format), of: folder.config("shop.db"), to: file)
        #expect(dumped.objects >= 1 && dumped.bytes == file.size)
        #expect(try folder.content(of: "shop.db") == original)
        #expect(try await service.inspect(file).objects == ["users", "names"])

        try folder.run("CREATE TABLE users (id INTEGER PRIMARY KEY, other); INSERT INTO users VALUES (5, 'old')", in: "copy.db")
        let inode = try FileManager.default.attributesOfItem(atPath: folder.path("copy.db"))[.systemFileNumber] as? Int
        // What is there stays, unless the user says something else.
        _ = try await failure { try await service.restore(file, into: folder.config("copy.db")) }
        #expect(try folder.run("SELECT * FROM users", in: "copy.db") == ["5|old"])

        let restored = try await service.restore(file, into: folder.config("copy.db"), options: RestoreOptions(replacesExisting: true))
        #expect(restored.objects == 2)
        #expect(try folder.run(SQLiteFolder.rows, in: "copy.db") == rows && rows.count == 2)
        #expect(try folder.run("SELECT name FROM sqlite_schema ORDER BY name", in: "copy.db") == ["names", "quiet", "users"])
        // SQLite wrote in the file: nobody put another one in its place (DMP-15).
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path("copy.db"))[.systemFileNumber] as? Int == inode)
        #expect(try folder.names.filter { !$0.contains(".db") }.isEmpty)
    }

    @Test func aDatabaseIsNeverCopiedOverItself() async throws {
        let path = folder.path("shop.db"), rows = try folder.run(SQLiteFolder.rows, in: "shop.db")
        for (mode, work) in [(FileDescriptor.AccessMode.readWrite, true), (.readOnly, false)] {
            let file = try FileDescriptor.open(path, mode)
            defer { try? file.close() }
            let error = try await failure {
                work ? try await service.dump(DumpRequest(format: .sql), of: folder.config("shop.db"), to: file) { _ in }
                    : try await service.restore(file, into: folder.config("shop.db"), options: RestoreOptions(replacesExisting: true)) { _ in }
            }
            #expect(error == .file("The file is the database itself. Choose another one."))
        }
        #expect(try folder.run(SQLiteFolder.rows, in: "shop.db") == rows)
    }

    // MARK: BigQuery

    @Test func bigQuerySaysWhatToDoInstead() async throws {
        let sessions = StubSessions(), stubbed = DumpService.test(sessions), reason = "BigQuery has no dumps. Export its tables and results as CSV or JSON."
        for format in DumpFormat.allCases { #expect(await stubbed.availability(of: format, for: Self.bigQuery) == .unavailable(reason)) }
        let file = try ScratchFile(Samples.postgres)
        #expect(await stubbed.availability(restoring: file.descriptor, for: Self.bigQuery) == .unavailable(reason))
        #expect(try await failure { try await stubbed.dump(DumpRequest(format: .sql), of: Self.bigQuery, to: file) } == .unsupported(reason))
        #expect(try await failure { try await stubbed.restore(file, into: Self.bigQuery) } == .unsupported(reason))
        #expect(sessions.log.configs.isEmpty)
        #expect(try file.text == Samples.postgres)
    }
}
