import DBCore
import Foundation
import Synchronization
import System
import Testing
@testable import DBWorkspaceUI

/// Dumps and restores of files and services (DMP-9, DMP-14, DMP-15). What a restore leaves behind depends on who runs it.
@MainActor
struct ServiceTransferTests {
    private static let turso = ConnectionService.libSQL

    private func draft(_ service: ConnectionService?, name: String = "Shop EU", _ configure: (DumpDraft) -> Void = { _ in }) throws -> (fixture: Fixture, draft: DumpDraft) {
        let fixture = try service.map { try Fixture(FakeServer(), $0, name: name) } ?? Fixture(), workspace = fixture.workspace
        let draft = DumpDraft(objects: [], database: "main", services: try #require(fixture.services.transfers), context: workspace.context, transfers: workspace.transfers)
        configure(draft)
        return (fixture, draft)
    }

    // MARK: Dumps

    @Test func aDumpIsNamedAfterWhatTheUserKnows() throws {
        func name(_ service: ConnectionService) throws -> String { try draft(service).draft.suggestedName(for: DumpRequest(format: .sql), on: Date(timeIntervalSince1970: 1_790_000_000)) }
        #expect(try name(Services.file).hasPrefix("notes-2026-"))
        #expect(try name(.file(SQLiteFile(path: "/Users/ada/History"))).hasPrefix("History-2026-"))
        #expect(try name(Services.d1).hasPrefix("Shop-EU-2026-"))
    }

    @Test func aDumpSaysWhatItCannotPromise() throws {
        func limit(_ service: ConnectionService?, _ format: DumpFormat = .sql) throws -> String? { try draft(service) { $0.format = format }.draft.knownLimit }
        #expect(try limit(Services.d1)?.contains("different moments") == true)
        #expect(try limit(Self.turso)?.contains("newer than others") == true)
        #expect(try limit(Services.file, .sqliteDatabase)?.contains("text that was deleted") == true)
        #expect(try limit(Services.file) == nil && limit(nil) == nil)
    }

    /// The driver refuses it, so nobody should have to find that out after choosing a file.
    @Test func aDatabaseFileNeverHasOnlyTheData() throws {
        let (_, draft) = try draft(Services.file) { $0.format = .sqliteDatabase }
        #expect(draft.request.format == .sqliteDatabase)
        draft.content = .dataOnly
        #expect(draft.request == DumpRequest(format: .sql, content: .dataOnly) && !draft.formats.contains(.sqliteDatabase))
        #expect(draft.knownLimit?.contains("goes to SQL") == true)
        draft.content = .structureOnly
        #expect(draft.request.format == .sqliteDatabase)
    }

    /// LITE-3: the file is never replaced, whatever name it has in the panel.
    @Test func aDumpNeverTakesThePlaceOfItsDatabase() async throws {
        let folder = TemporaryFolder(), file = folder.url.appending(path: "notes.db"), other = folder.url.appending(path: "other name.db")
        try Data("the database".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: file)
        let (fixture, draft) = try draft(.file(SQLiteFile(path: file.path(percentEncoded: false)))) { $0.format = .sqliteDatabase }
        for url in [file, other] {
            fixture.saveLocation.url = url
            draft.format = .sqliteDatabase
            draft.save()
            try await until { draft.problem != nil }
            #expect(draft.problem == "“\(url.lastPathComponent)” is the database itself. Choose another name.")
        }
        #expect(fixture.dumps.dumped.isEmpty && fixture.workspace.transfers.all.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8) == "the database")
    }

    // MARK: What a restore leaves

    private func restore(_ service: ConnectionService, warnings: [String] = [], progress: DumpProgress? = nil, _ outcome: Result<DumpReport, DBError>, stops: Bool = false) async throws -> Transfer {
        let inspection = DumpInspection(format: .sql, engine: .sqlite, objects: ["a", "b"], warnings: warnings)
        let transfer = Transfer(.restore(inspection, RestoreOptions()), connection: try Fixture(FakeServer(), service).workspace.connection, database: "main", url: URL(filePath: "/tmp/a.sql"), size: 90)
        let gate = Gate()
        transfer.run({ report in
            if let progress { report(progress) }
            await gate.wait()
            return try outcome.get()
        }, onEnd: { _ in })
        if stops { transfer.stop() }
        gate.open()
        await transfer.end()
        return transfer
    }

    private static let halfway = DumpProgress(current: "a", completedObjects: 1, totalObjects: 2, bytes: 40, totalBytes: 90)

    /// Its warnings are about other things: one transaction has the whole file.
    @Test func aFileUndoesEverything() async throws {
        let failed = try await restore(Services.file, warnings: ["It has a trigger."], progress: Self.halfway, .failure(.server(ServerError(message: "UNIQUE constraint failed"))))
        #expect(!failed.mayLeaveChanges && failed.aftermath == "SQLite undid the whole restore, so “notes.db” is as it was.")
        let stopped = try await restore(Services.file, progress: Self.halfway, .failure(.cancelled), stops: true)
        #expect(stopped.phase == .stopped(nil) && stopped.aftermath == failed.aftermath)
    }

    /// Nobody can stop an import that D1 has, so stopping it is not the same as undoing it.
    @Test func d1GoesOnWithoutTheApp() async throws {
        let failed = try await restore(Services.d1, progress: Self.halfway, .failure(.server(ServerError(message: "near line 3: syntax error"))))
        #expect(failed.mayLeaveChanges && failed.aftermath == "Cloudflare D1 undoes a restore that fails, so “Shop” is as it was.")
        #expect(failed.stopWarning.contains("goes on with the restore"))
        let early = try await restore(Services.d1, .failure(.cancelled), stops: true)
        #expect(early.aftermath == "Cloudflare D1 had not started with the file, so “Shop” is as it was.")
        let late = try await restore(Services.d1, progress: Self.halfway, .failure(.cancelled), stops: true)
        #expect(late.aftermath?.contains("goes on with it. Look at what “Shop” has") == true)
        let unknown = try await restore(Services.d1, progress: Self.halfway, .failure(.outcomeUnknown("D1 goes on with the import.")), stops: true)
        #expect(unknown.aftermath == "Look at what “Shop” has before you restore it again.")
    }

    @Test func tursoMaySaveAPart() async throws {
        let failed = try await restore(Self.turso, progress: Self.halfway, .failure(.connection("Lost. What the file has until line 40 is saved.")))
        #expect(failed.mayLeaveChanges && failed.aftermath == "Turso can save a restore in parts, so a part of the file may be in “Shop”. The message says how far it got.")
        let stopped = try await restore(Self.turso, progress: Self.halfway, .success(DumpReport(objects: 1, items: 4, bytes: 40, warnings: ["The restore was stopped."])), stops: true)
        #expect(stopped.aftermath == "Turso can save a restore in parts, so a part of the file may be in “Shop”.")
        #expect(try await restore(Self.turso, .failure(.connection("Refused."))).aftermath == "It ended before it said that anything had changed in “Shop”.")
    }

    @Test func eachServicePromisesWhatItDoes() throws {
        func undo(_ service: ConnectionService?, _ engine: Engine = .postgres, warnings: [String] = []) throws -> RestoreUndo {
            let connection = try service.map { try Fixture(FakeServer(), $0) } ?? Fixture(engine: engine)
            return RestoreUndo(connection.workspace.connection, DumpInspection(format: .sql, warnings: warnings))
        }
        #expect(try undo(Services.file, warnings: ["x"]) == .whole && undo(Services.d1) == .onlyFailures && undo(Self.turso) == .inParts)
        #expect(try undo(nil) == .whole && undo(nil, warnings: ["VACUUM"]) == .unlessWarned && undo(nil, .mysql) == .nothing)
        for undo in [RestoreUndo.whole, .unlessWarned, .onlyFailures, .inParts, .nothing] {
            for text in [undo.promise("Turso"), undo.stopWarning("Turso"), undo.closingNote("Turso")] { #expect(text.hasSuffix(".") && !text.contains("SQLite")) }
        }
    }

    // MARK: Files

    /// Closing a database that another window has open takes away the locks of SQLite, so the app decides when.
    @Test func theAppLetsGoOfTheChosenFile() async throws {
        let fixture = try Fixture(), url = fixture.folder.url.appending(path: "shop.db")
        try Data("what the user saw".utf8).write(to: url)
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres))
        let keeper = Keeper(), services = TransferServices(dumps: fixture.dumps, copies: fixture.copies, files: fixture.files, close: { file in keeper.files.withLock { $0.append(file) } })
        let draft = RestoreDraft(url: url, database: "shop", services: services, context: fixture.workspace.context, transfers: fixture.workspace.transfers)
        draft.read()
        try await until { !draft.isReading }
        let files = keeper.files.withLock(\.self)
        #expect(files.count == 1)
        // It is still open.
        for file in files { try file.close() }
    }

    private final class Keeper: Sendable { let files = Mutex<[FileDescriptor]>([]) }
}
