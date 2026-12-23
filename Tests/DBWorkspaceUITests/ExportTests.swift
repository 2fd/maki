import DBCore
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct ExportTests {
    private let folder = TemporaryFolder()

    private func export(_ fixture: Fixture, _ configure: (ExportModel) -> Void) async throws -> ExportModel {
        fixture.saveLocation.url = folder.url.appending(path: "out.txt")
        fixture.workspace.perform(.export)
        let export = try #require(try fixture.table().export)
        configure(export)
        export.start()
        try await until { export.phase != .choosing && !export.isRunning }
        return export
    }

    private var text: String { get throws { try String(contentsOf: folder.url.appending(path: "out.txt"), encoding: .utf8) } }
    private var files: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false)) } }

    @Test func writesTheWholeTableInPagesWithAFixedOrder() async throws {
        let fixture = try Fixture(FakeServer([.users(ExportModel.chunkSize + 7)]), rowsPerPage: 10)
        try await fixture.open()
        let export = try await export(fixture) { $0.format = .csv }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: ExportModel.chunkSize + 7, nil))
        #expect(fixture.saveLocation.suggestion == "users.csv")
        let requests = fixture.server.requests.suffix(2)
        #expect(requests.map(\.offset) == [0, ExportModel.chunkSize])
        #expect(requests.allSatisfy { $0.sort.map(\.column) == ["id"] })
        // The notes have line breaks inside quotes.
        #expect(try text.components(separatedBy: "\r\n").count == ExportModel.chunkSize + 7 + 2)
        #expect(try files == ["out.txt"])
    }

    @Test func onlyTheSelectedRowsAsSQL() async throws {
        let fixture = try Fixture(FakeServer([.users(), .log()]))
        let table = try await fixture.open("log")
        table.select(GridSelection(rows: [1, 2], cell: nil))
        let export = try await export(fixture) {
            #expect($0.scope == .selection)
            $0.format = .sql
        }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: 2, nil))
        #expect(try text == "INSERT INTO \"public\".\"log\" (\"message\", \"level\") VALUES ('Message 1', 1);\nINSERT INTO \"public\".\"log\" (\"message\", \"level\") VALUES ('Message 2', 2);\n")
    }

    @Test func aTableWithoutAKeyIsReadAtOnce() async throws {
        let fixture = try Fixture(FakeServer([.log(8)]), rowsPerPage: 3)
        try await fixture.open("log")
        let export = try await export(fixture) { $0.format = .json }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: 8, nil))
        #expect(fixture.server.requests.last?.limit == ExportModel.maximumWithoutKey)
        #expect(try JSONSerialization.jsonObject(with: Data(text.utf8)) is [Any])
    }

    // MARK: Documents

    /// The rows of a CSV as cells. The tests do not write quotes.
    private var cells: [[String]] { get throws { try text.split(separator: "\r\n").map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) } } }

    @Test func eachValueOfADocumentGoesToItsOwnColumn() async throws {
        let common = (0..<ExportModel.chunkSize).map { #"{"_id":\#($0),"name":"N\#($0)","email":"n\#($0)@x.com"}"# }
        let last = [#"{"_id":\#(ExportModel.chunkSize),"email":"bob@x.com","name":"Bob","phone":"555"}"#, #"{"_id":\#(ExportModel.chunkSize + 1),"phone":"\"7\"\r\n8,9"}"#]
        let fixture = try Fixture(FakeServer([.collection(common + last)]), engine: .mongodb, rowsPerPage: 10)
        try await fixture.open("things")
        let export = try await export(fixture) { ($0.format, $0.scope) = (.csv, .all) }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: common.count + 2, nil))
        #expect(try cells.first == ["_id", "name", "email", "phone"])
        // The rows from before the new field was seen have a place for it too.
        #expect(try cells[1] == ["0", "N0", "n0@x.com", ""])
        #expect(try cells[common.count] == ["\(common.count - 1)", "N\(common.count - 1)", "n\(common.count - 1)@x.com", ""])
        #expect(try cells[common.count + 1] == ["\(common.count)", "Bob", "bob@x.com", "555"])
        #expect(try text.hasSuffix("\(common.count + 1),,,\"\"\"7\"\"\r\n8,9\"\r\n"))
        #expect(try files == ["out.txt"])
    }

    @Test func columnsThatAppearSeveralTimesCompleteTheRowsBefore() async throws {
        let file = RowFile(url: folder.url.appending(path: "out.txt"), format: .csv, options: ExportOptions())
        func rows(_ documents: String...) throws -> ResultSet {
            let table = FakeTable.collection(documents)
            return ResultSet(columns: table.structure.columns.map { ResultColumn(name: $0.name) }, rows: table.rows, documents: documents)
        }
        try await file.append(rows(#"{"_id":1,"a":"x\r\n\"y"}"#, #"{"_id":2}"#))
        try await file.append(rows(#"{"_id":3,"b":1}"#))
        try await file.append(rows(#"{"_id":4,"a":""}"#))
        try await file.append(rows(#"{"_id":5,"c":1,"d":2,"b":3}"#))
        try await file.finish()
        #expect(try text == "_id,a,b,c,d\r\n1,\"x\r\n\"\"y\",,,\r\n2,,,,\r\n3,,1,,\r\n4,\"\",,,\r\n5,,3,1,2\r\n")
        #expect(try files == ["out.txt"])
    }

    @Test func documentsAsJSONKeepAllTheirFields() async throws {
        let documents = (0..<ExportModel.chunkSize).map { #"{"_id":\#($0)}"# } + [#"{"_id":-1,"z":true}"#]
        let fixture = try Fixture(FakeServer([.collection(documents)]), engine: .mongodb, rowsPerPage: 10)
        try await fixture.open("things")
        _ = try await export(fixture) { ($0.format, $0.scope) = (.json, .all) }
        let objects = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        #expect(objects.count == documents.count && objects.last?["z"] as? Bool == true)
    }

    @Test func aTableThatChangesItsColumnsMeanwhileFails() async throws {
        let file = RowFile(url: folder.url.appending(path: "out.txt"), format: .csv, options: ExportOptions())
        try await file.append(ResultSet(columns: [ResultColumn(name: "a"), ResultColumn(name: "b")], rows: [[.int(1), .int(2)]]))
        await #expect(throws: Failure.self) { try await file.append(ResultSet(columns: [ResultColumn(name: "b"), ResultColumn(name: "a")], rows: [[.int(2), .int(1)]])) }
        await file.discard()
        #expect(try files == [])
    }

    // MARK: Answers that the server cuts

    @Test func anAnswerThatWasCutGoesOnWhereItEnded() async throws {
        let fixture = try Fixture(FakeServer([.users(50)]))
        try await fixture.open()
        fixture.server.state.withLock { $0.largestAnswer = 12 }
        let before = fixture.server.requests.count
        let export = try await export(fixture) { ($0.format, $0.scope) = (.json, .all) }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: 50, nil))
        #expect(fixture.server.requests.dropFirst(before).map(\.offset) == [0, 12, 24, 36, 48])
        let objects = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        #expect(objects.map { $0["id"] as? Int } == (1...50).map { $0 })
    }

    @Test func anAnswerThatIsCutBeforeItsFirstRowFails() async throws {
        let fixture = try Fixture(FakeServer([.users(50)]))
        try await fixture.open()
        fixture.server.state.withLock { $0.largestAnswer = 0 }
        let export = try await export(fixture) { $0.scope = .all }
        guard case .failed = export.phase else { throw Failure("It should have failed.") }
        #expect(try files == [])
    }

    @Test func withoutAKeyACutIsSaid() async throws {
        let fixture = try Fixture(FakeServer([.log(50)]))
        try await fixture.open("log")
        fixture.server.state.withLock { $0.largestAnswer = 12 }
        let export = try await export(fixture) { $0.scope = .all }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: 12, .noKey))
    }

    // MARK: Rows with changes

    @Test func thePageLeavesOutTheRowsThatAreMarkedToDelete() async throws {
        let fixture = try Fixture(FakeServer([.users(3)]))
        let table = try await fixture.open()
        try fixture.edit { try table.commit(.text("new@example.com"), to: GridCell(row: 0, column: 1)) }
        fixture.edit { table.deleteRows([1]) }
        table.select(GridSelection(rows: [0, 1]))
        let export = try await export(fixture) {
            #expect($0.selection.rows.count == 1)
            ($0.format, $0.scope) = (.json, .page)
        }
        #expect(export.phase == .finished(folder.url.appending(path: "out.txt"), rows: 2, nil))
        let objects = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        #expect(objects.map { $0["email"] as? String } == ["new@example.com", "omar.haddad3@example.com"])
        // A copy is what the user selected.
        #expect(table.selectedResult.rows.count == 2)
    }

    @Test func aFailureLeavesTheOldFileAlone() async throws {
        let fixture = try Fixture()
        try await fixture.open()
        let old = folder.url.appending(path: "out.txt")
        try Data("old".utf8).write(to: old)
        fixture.server.fail(.browse, .timeout("Too slow."))
        let export = try await export(fixture) { $0.scope = .all }
        #expect(export.phase == .failed(Failure("Too slow.")))
        #expect(try text == "old")
        #expect(try files == ["out.txt"])
    }

    @Test func aFolderThatIsNotThereIsExplained() async throws {
        let fixture = try Fixture()
        try await fixture.open()
        fixture.saveLocation.url = folder.url.appending(path: "missing/out.csv")
        fixture.workspace.perform(.export)
        let export = try #require(try fixture.table().export)
        export.start()
        try await until { export.phase != .choosing && !export.isRunning }
        #expect(export.phase == .failed(Failure("The file could not be created in “missing”: No such file or directory.")))
    }

    @Test func cancellingRemovesWhatWasWritten() async throws {
        let fixture = try Fixture(FakeServer([.users(ExportModel.chunkSize * 2)]))
        let table = try await fixture.open()
        fixture.saveLocation.url = folder.url.appending(path: "out.txt")
        fixture.workspace.perform(.export)
        let export = try #require(table.export)
        let first = fixture.server.hold(.browse)
        export.start()
        try await until { export.isRunning }
        first.open()
        let second = fixture.server.hold(.browse)
        try await until { export.phase == .running(rows: ExportModel.chunkSize) }
        export.cancel()
        second.open()
        try await until { !export.isRunning }
        #expect(export.phase == .choosing)
        #expect(try files == [])
        export.cancel()
        #expect(table.export == nil)
    }

    @Test func aPanelThatIsCancelledChangesNothing() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        fixture.workspace.perform(.export)
        let export = try #require(table.export)
        export.start()
        await settle()
        #expect(export.phase == .choosing)
        #expect(fixture.workspace.canPerform(.saveChanges) == false)
    }
}
