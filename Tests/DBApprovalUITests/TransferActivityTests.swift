import DBCore
import DBStore
import Foundation
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// Dumps and restores in the log (DMP-12).
@MainActor
struct TransferActivityTests {
    private let folder: TemporaryFolder
    private let history: HistoryStore
    private let connections = [makeConnection(access: .readWrite), makeConnection("Events", engine: .mongodb, access: .readWrite), makeConnection("Cache", engine: .redis, access: .readWrite)]
    private var shop: ConnectionConfig { connections[0] }

    init() throws {
        folder = try TemporaryFolder()
        history = HistoryStore(url: folder.url.appending(path: "history.sqlite"))
    }

    private func recorded(_ record: AuditRecord) async throws -> ActivityItem {
        await StoreAuditSink(history: history, connections: StubDirectory(connections: connections)).record(record)
        return ActivityItem(try #require(try await history.page().entries.first))
    }

    private let partial = "/Users/ada/shop.dump.partial"
    private func transfer(_ path: String, warnings: [String] = []) -> AgentTransfer {
        AgentTransfer(path: path, format: .postgresCustom, bytes: 4_200, objects: 12, items: 3_410, warnings: warnings)
    }
    private func fact(_ label: String, of item: ActivityItem) -> String? { item.transferFacts.first { $0.label == label }?.value }

    @Test func aDumpKeepsWhatItWas() async throws {
        let request = DumpRequest(format: .postgresCustom, objects: [ObjectRef(schema: "public", name: "orders"), ObjectRef(name: "customers")], content: .dataOnly)
        let item = try await recorded(makeRecord(.dump(request, path: partial), on: shop, outcome: .succeeded(rows: 3_410), transfer: transfer(partial)))
        #expect(item.kind == .dump && item.entry.kind == .dump && !item.isStatement && !item.isSchemaRequest)
        #expect(item.summary == "Dump to shop.dump, data only: public.orders, customers" && item.entry.isStatementComplete)
        // The tool gives the file its name when it is complete.
        #expect(item.entry.file == HistoryFile(path: "/Users/ada/shop.dump", bytes: 4_200))
        #expect(item.fileToShow?.path(percentEncoded: false) == "/Users/ada/shop.dump")
        #expect(item.outcome == .init("Dumped", .success))
        #expect(item.explanation == "You approved it and it ran.")
        #expect(item.result == "12 objects, \(3_410.formatted()) rows")
        #expect(item.transferFacts.map(\.label) == ["File", "Size", "Format", "Contents"])
        #expect(fact("Contents", of: item) == "Data only")
    }

    @Test func aRestoreKeepsTheHash() async throws {
        let item = try await recorded(makeRecord(makeRestore(options: RestoreOptions(replacesExisting: true)), on: shop, outcome: .succeeded(rows: nil), transfer: transfer("/Users/ada/Downloads/shop.dump")))
        #expect(item.kind == .restore && item.entry.kind == .restore)
        #expect(item.summary == "Restore shop.dump, replacing what already exists")
        #expect(item.entry.file == HistoryFile(path: "/Users/ada/Downloads/shop.dump", bytes: 48_300_000))
        #expect(item.outcome == .init("Restored", .success) && item.result == "12 objects")
        #expect(item.transferFacts.map(\.label) == ["File", "Size", "Format", "From", "Options", "SHA-256"])
        #expect(fact("SHA-256", of: item) == sampleHash && fact("From", of: item) == "PostgreSQL 17.5")
        #expect(fact("Options", of: item) == "Replaces what already exists. Leaves out owners and permissions.")
    }

    /// `--database` can choose another one than the one of the connection, and the log has to say which one was overwritten.
    @Test func theDatabaseIsInTheLog() async throws {
        let done = AuditOutcome.succeeded(rows: 1)
        let restore = try await recorded(makeRecord(makeRestore(options: RestoreOptions(replacesExisting: true)), on: shop, database: "archive", outcome: done))
        #expect(restore.entry.database == "archive" && restore.summary == "Restore shop.dump into “archive”, replacing what already exists")
        let dump = try await recorded(makeRecord(.dump(DumpRequest(format: .sql), path: partial), on: shop, database: "archive", outcome: .denied(.deniedByUser)))
        #expect(dump.entry.database == "archive" && dump.summary == "Dump “archive” to shop.dump")
        let redis = try await recorded(makeRecord(makeRestore("/a", DumpInspection(format: .redisKeys)), on: connections[2], database: "0", outcome: done))
        #expect(redis.summary == "Restore a into “Database 0”")
        #expect(try await recorded(makeRecord(.query(statement: "SELECT 1"), on: shop, database: "archive")).entry.database == "archive")
        // The requester writes this name too.
        let secret = try await recorded(makeRecord(makeRestore(), on: shop, database: "postgres://ada:hunter2@db/shop", outcome: .running))
        #expect(secret.entry.database?.contains("hunter2") == false && !secret.summary.contains("hunter2"))
    }

    /// The file of `mysqldump` drops each table, so the log must not say that nothing was replaced.
    @Test func whatTheFileDropsIsNotDenied() async throws {
        let inspection = DumpInspection(format: .sql, engine: .postgres, isDestructive: true)
        let item = try await recorded(makeRecord(makeRestore("/tmp/a.sql", inspection), on: shop, outcome: .succeeded(rows: 1)))
        #expect(fact("Options", of: item) == "Replaces only what the file itself drops or changes. Leaves out owners and permissions.")
        let rows = try await recorded(makeRecord(makeRestore("/tmp/a.sql", DumpInspection(format: .sql, engine: .postgres, addsRows: true)), on: shop, outcome: .succeeded(rows: 1)))
        #expect(fact("Options", of: rows) == "Doesn’t replace what already exists. Adds rows to the ones that the tables already have. Leaves out owners and permissions.")
    }

    @Test func whatTheUserStoppedIsNotAFailure() async throws {
        let lost = AuditOutcome.outcomeUnknown(message: "The time limit passed.")
        let mongo = try await recorded(makeRecord(makeRestore(), on: connections[1], outcome: lost, stop: .init()))
        #expect(mongo.outcome == .init("Stopped", .warning, symbol: "stop.circle") && mongo.entry.errorMessage == nil && mongo.entry.wasAnswered)
        #expect(mongo.explanation == "You approved it, and then you stopped it. MongoDB can’t undo a restore, so part of it may be in the database.")
        let postgres = try await recorded(makeRecord(makeRestore(), on: shop, outcome: lost, stop: .init()))
        #expect(postgres.explanation == "You approved it, and then you stopped it. PostgreSQL undid it, unless the file has statements that don’t work inside a transaction.")
        let redis = try await recorded(makeRecord(makeRestore(), on: connections[2], outcome: lost, stop: .init(notes: ["2 of 5 keys were restored and stay."])))
        #expect(redis.outcome.title == "Stopped" && redis.warnings == ["2 of 5 keys were restored and stay."])
        let dump = try await recorded(makeRecord(.dump(DumpRequest(format: .sql), path: partial), on: shop, outcome: .failed(message: "The dump was cancelled."), stop: .init()))
        #expect(dump.outcome.title == "Stopped" && dump.explanation == "You approved it, and then you stopped it. Nothing was saved." && dump.fileToShow == nil)
    }

    /// Only a restore asks: a dump that stops loses nothing.
    @Test func stoppingARestoreSaysWhatStays() async throws {
        #expect(try await recorded(makeRecord(makeRestore(), on: connections[1], outcome: .running)).stopWarning == "MongoDB can’t undo a restore, so what it already did stays in the database.")
        #expect(try await recorded(makeRecord(makeRestore(), on: shop, outcome: .running)).stopWarning?.hasPrefix("PostgreSQL undoes it, unless") == true)
        #expect(try await recorded(makeRecord(.dump(DumpRequest(format: .sql), path: partial), on: shop, outcome: .running)).stopWarning == nil)
    }

    /// An incomplete dump never looks like a complete one (DMP-4).
    @Test func whatWasLeftOutIsSaid() async throws {
        let one = try await recorded(makeRecord(.dump(DumpRequest(format: .sql), path: partial), on: shop, outcome: .succeeded(rows: 1), transfer: transfer(partial, warnings: ["“audit” was left out."])))
        #expect(one.outcome == .init("Dumped", .warning) && one.warnings == ["“audit” was left out."])
        #expect(one.explanation == "You approved it and it ran, with 1 warning.")
        let two = try await recorded(makeRecord(makeRestore(), on: shop, outcome: .succeeded(rows: 1), transfer: transfer("/a", warnings: ["One.", "Two."])))
        #expect(two.explanation == "You approved it and it ran, with 2 warnings.")
    }

    @Test func nobodyKnowsHowItEnded() async throws {
        let lost = AuditOutcome.outcomeUnknown(message: "The connection was lost.")
        let restore = try await recorded(makeRecord(makeRestore(), on: shop, outcome: lost))
        #expect(restore.outcome.title == "Unknown" && restore.explanation == "You approved it, and nobody knows how it ended. All of it or a part may be in the database.")
        #expect(restore.entry.errorMessage == "The connection was lost.")
        let dump = try await recorded(makeRecord(.dump(DumpRequest(format: .sql), path: partial), on: shop, outcome: lost))
        #expect(dump.explanation == "You approved it, and nobody knows how it ended. The file may not be complete.")
        #expect(dump.entry.file == HistoryFile(path: partial) && dump.fileToShow == nil)
    }

    /// What was running when the app ended.
    @Test func aRequestThatTheAppDidNotSeeEnd() async throws {
        let running = try await recorded(makeRecord(makeRestore(), on: shop, outcome: .running, duration: nil))
        #expect(running.outcome.title == "Running" && running.fileToShow != nil)
        try await history.closeUnfinishedEntries("The app ended before it did.")
        let closed = ActivityItem(try #require(try await history.page().entries.first))
        #expect(closed.outcome.title == "Unknown" && closed.explanation.hasSuffix("may be in the database.") && fact("SHA-256", of: closed) == sampleHash)
    }

    /// Only PostgreSQL can undo it (DMP-9).
    @Test func aRestoreThatFailedMayLeaveAPart() async throws {
        let failed = AuditOutcome.failed(message: "E11000 duplicate key")
        #expect(try await recorded(makeRecord(makeRestore(), on: shop, outcome: failed)).explanation == "You approved it, but it failed.")
        let mongo = try await recorded(makeRecord(makeRestore(), on: connections[1], outcome: failed))
        #expect(mongo.explanation == "You approved it, but it failed. MongoDB can’t undo a restore, so part of it may be in the database.")
        // It never got to the server.
        #expect(try await recorded(makeRecord(makeRestore(), on: connections[1], outcome: failed, wasAnswered: false)).explanation == "It failed before you were asked. It didn’t run.")
    }

    @Test func aRequestThatEndedBeforeTheFileWasRead() async throws {
        let dump = try await recorded(makeRecord(.dump(nil, path: ""), on: shop, outcome: .blocked(reasons: ["The request has no open file."])))
        #expect(dump.summary == "Dump" && dump.entry.file == nil && dump.transferFacts.isEmpty)
        #expect(dump.explanation == "\(AppIdentity.appName) refused it without asking you. It didn’t run.")
        let restore = try await recorded(makeRecord(.restore(RestoreSource(path: "/tmp/notes.txt", size: 12), options: RestoreOptions()), on: shop, outcome: .blocked(reasons: ["It is not a dump."])))
        #expect(restore.summary == "Restore notes.txt" && restore.transferFacts.map(\.label) == ["File", "Size", "Options"])
    }

    @Test func eachEngineHasItsWords() async throws {
        let mongo = try await recorded(makeRecord(.dump(DumpRequest(format: .mongoArchive), path: "/a"), on: connections[1], outcome: .succeeded(rows: 1), transfer: transfer("/a")))
        #expect(mongo.result == "12 collections, 1 document")
        let redis = try await recorded(makeRecord(makeRestore("/a", DumpInspection(format: .redisKeys, engine: .redis)), on: connections[2], outcome: .succeeded(rows: 5), transfer: transfer("/a")))
        #expect(redis.result == "5 keys" && fact("Options", of: redis) == "Doesn’t replace what already exists.")
        #expect(redis.entry.isStatementComplete)
        // Keys have no structure to leave out.
        let keys = try await recorded(makeRecord(.dump(DumpRequest(format: .redisKeys), path: "/a"), on: connections[2], outcome: .succeeded(rows: 5), transfer: transfer("/a")))
        #expect(keys.transferFacts.map(\.label) == ["File", "Size", "Format"])
    }

    @Test func aRequestCanBeFoundByItsFileAndObjects() async throws {
        _ = try await recorded(makeRecord(.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "invoices")]), path: "/tmp/weekly.sql.partial"), on: shop, outcome: .denied(.deniedByUser)))
        for text in ["weekly", "invoices"] { #expect(try await history.page(matching: HistoryFilter(text: text)).entries.count == 1) }
        let many = (1...300).map { ObjectRef(name: "table_\($0)") }
        let item = try await recorded(makeRecord(.dump(DumpRequest(format: .sql, objects: many), path: "/a"), on: shop))
        #expect(item.entry.statement.hasSuffix("table_200…"))
    }

    @Test func namesFromFilesAreEscaped() async throws {
        let inspection = DumpInspection(format: .sql, engine: .postgres, source: "Postgre\u{202E}SQL")
        let item = try await recorded(makeRecord(makeRestore("/tmp/a\u{200B}\nb.sql", inspection), on: shop, outcome: .succeeded(rows: 1), transfer: transfer("/a", warnings: ["x\u{202E}y"])))
        #expect(fact("File", of: item) == "/tmp/a⟨U+200B⟩⟨U+000A⟩b.sql" && fact("From", of: item) == "Postgre⟨U+202E⟩SQL")
        #expect(item.summary == "Restore a⟨U+200B⟩ b.sql")
    }

    /// Servers and files quote statements, and the store does not look into the details (CON-9).
    @Test func noSecretReachesTheDisk() async throws {
        let secret = "correct-horse", quote = "ALTER ROLE ada PASSWORD '\(secret)'"
        let inspection = DumpInspection(format: .sql, engine: .postgres, source: quote, warnings: ["Not usual: \(quote)"])
        _ = try await recorded(makeRecord(makeRestore("/tmp/a.sql", inspection), on: shop, outcome: .succeeded(rows: 1), transfer: transfer("/tmp/a.sql", warnings: ["Could not run \(quote)"])))
        _ = try await recorded(makeRecord(makeRestore("/tmp/a.sql", inspection), on: shop, outcome: .denied(.deniedByUser)))
        for file in try FileManager.default.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: nil) {
            #expect(try Data(contentsOf: file).range(of: Data(secret.utf8)) == nil, "\(file.lastPathComponent)")
        }
    }

    /// What another version wrote in another way does not hide the rest.
    @Test func detailsOfOtherVersionsAreShown() {
        func item(_ details: String, _ kind: HistoryKind) -> ActivityItem {
            ActivityItem(HistoryEntry(connectionID: nil, connectionName: "Shop", engine: nil, origin: .agent, kind: kind, statement: "Dump to a", status: .succeeded, details: Data(details.utf8), file: HistoryFile(path: "/a")))
        }
        let newer = item(#"{"kind":"clone","peer":{"chain":[{"pid":1,"name":"claude"}]},"transfer":{"format":"parquet","warnings":[]}}"#, .dump)
        #expect(newer.kind == .dump && newer.requester?.name == "claude" && newer.transferFacts.map(\.label) == ["File"])
        #expect(item("", .restore).kind == .restore && item("", .restore).outcome.title == "Restored" && item("", .restore).result == nil)
        // Before the store had kinds.
        #expect(item(#"{"kind":"schema","peer":{"chain":[]}}"#, .statement).kind == .schema)
    }
}
