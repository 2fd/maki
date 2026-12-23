import DBCore
import DBDesign
import DBLanguage
import Foundation
import Testing
@testable import DBWorkspaceUI

/// Collections of MongoDB: reading and changing whole documents (DOC-1, DOC-3).
@MainActor
struct DocumentTests {
    private func fixture(_ table: FakeTable = .customers(), safeMode: SafeMode = .off, rowsPerPage: Int = 500) async throws -> (Fixture, TableTabModel) {
        let fixture = try Fixture(FakeServer([table]), engine: .mongodb, safeMode: safeMode, rowsPerPage: rowsPerPage)
        return (fixture, try await fixture.open(table.ref.name))
    }

    private func select(_ row: Int, in table: TableTabModel) { table.select(GridSelection(rows: [row], cell: GridCell(row: row, column: 0))) }

    /// Opens the editor of a row, or of a new document.
    private func edit(_ row: Int?, _ fixture: Fixture, _ table: TableTabModel) throws -> DocumentEditor {
        if let row { select(row, in: table) }
        fixture.workspace.perform(row == nil ? .addRow : .edit)
        guard let editor = table.documentEditor else { throw Failure("The editor did not open.") }
        return editor
    }

    private func value(_ field: String, of document: String?) throws -> MongoValue? { try document.map { try MongoDocument(extendedJSON: $0)[field] } ?? nil }

    // MARK: Reading

    @Test func theSameRowsAreShownAsAGridAndAsJSON() async throws {
        let (fixture, table) = try await fixture()
        #expect(table.content.columns.first?.name == "_id")
        #expect(table.content.columns.allSatisfy { !$0.isEditable })
        #expect(table.shownDocuments == fixture.server.documents(of: "customers"))
        #expect(table.rowsText == "6 documents")
        select(2, in: table)
        fixture.workspace.perform(.showDocuments)
        #expect(table.face == .documents)
        #expect(table.selection.rows == [2])
        #expect(!fixture.workspace.canPerform(.showDocuments))
        #expect(fixture.workspace.title(of: .showData) == "Show as grid")
        // Everything that works with rows works here too.
        for command in [WorkspaceCommand.edit, .duplicateRows, .deleteRows, .copy(.json), .toggleFilters, .export] { #expect(fixture.workspace.canPerform(command)) }
    }

    @Test func aTableHasNoJSONFace() async throws {
        let fixture = try Fixture()
        try await fixture.open()
        #expect(!fixture.workspace.canPerform(.showDocuments))
        #expect(!fixture.workspace.canPerform(.edit))
    }

    @Test func theFilterIsWrittenAsInFind() async throws {
        let (fixture, table) = try await fixture()
        #expect(table.filter.mode == .text)
        fixture.workspace.perform(.toggleFilters)
        table.filter.text = #"{status: "paused"}"#
        table.applyFilter()
        try await until { !table.isLoading }
        #expect(fixture.server.requests.last?.filter == .raw(#"{status: "paused"}"#))
        #expect(table.content.rows.count == 1)
        table.filter.text = "{status:"
        table.applyFilter()
        try await until { !table.isLoading }
        #expect(table.failure?.reason.detail == "At the end of the filter.")
        #expect(table.failure?.isAboutFilter == true)
        #expect(table.content.rows.count == 1)
        select(0, in: table)
        table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 2)))
        fixture.workspace.perform(.filterByValue)
        #expect(table.filter.mode == .conditions)
        #expect(table.filter.conditions.map(\.value) == ["paused"])
    }

    // MARK: Editing

    @Test func anEditedDocumentKeepsItsTypesAndWaitsToBeSaved() async throws {
        let (fixture, table) = try await fixture()
        let editor = try edit(1, fixture, table)
        #expect(editor.text.contains(#""visits": { "$numberLong": "1" }"#))
        #expect(!editor.canKeep)
        editor.text = editor.text.replacing(#""age": 24"#, with: #""age": 25"#)
        #expect(editor.check == .valid(try MongoDocument(extendedJSON: editor.text), []))
        fixture.edit { editor.keep() }
        #expect(table.documentEditor == nil)
        #expect(table.unsavedChangeCount == 1)
        #expect(table.content.rowStatus == [1: .edited])
        #expect(table.content.editedCells == [GridCell(row: 1, column: 3)])
        #expect(table.content.rows[1][3] == .int(25))
        #expect(fixture.server.applied.isEmpty)

        let review = try await fixture.review(table)
        review.save()
        try await until { table.review == nil && !table.isLoading }
        let saved = fixture.server.documents(of: "customers")[1]
        #expect(try value("age", of: saved) == .int32(25))
        #expect(try value("visits", of: saved) == .int64(1))
        #expect(try value("balance", of: saved)?.typeName == "decimal")
        #expect(try value("createdAt", of: saved)?.typeName == "date")
        #expect(table.unsavedChangeCount == 0)
        guard case .replaceDocument(let identity, _)? = fixture.server.applied.first?.changes.changes.first else { throw Failure("The document was not replaced.") }
        #expect(identity == ["_id": .json(#"{"$oid":"65f1a0b2c3d4e5f6a7b80001"}"#)])
    }

    @Test func aChangeOfTypeIsSaid() async throws {
        let (fixture, table) = try await fixture()
        let editor = try edit(1, fixture, table)
        editor.text = editor.text.replacing(#"{ "$numberLong": "1" }"#, with: "1").replacing(#"{ "$date": "2026-03-02T10:24:00Z" }"#, with: #""2026-03-02""#).replacing(#""quantity": 2"#, with: #""quantity": "2""#)
        guard case .valid(_, let changes) = editor.check else { throw Failure("It should be valid.") }
        #expect(changes == [TypeChange(path: "visits", old: "long", new: "int"), TypeChange(path: "createdAt", old: "date", new: "string"), TypeChange(path: "orders.0.quantity", old: "int", new: "string")])
        #expect(editor.canKeep)
    }

    @Test func mistakesAreShownWhereTheyAre() async throws {
        let (fixture, table) = try await fixture()
        let editor = try edit(0, fixture, table)
        editor.text = "{\n  \"a\": 1,\n  \"b\": oops\n}"
        #expect(editor.problemLine == 3)
        #expect(!editor.canKeep)
        editor.revealProblem()
        #expect(editor.selection.lowerBound == editor.marker?.offset)
        editor.keep()
        #expect(table.documentEditor != nil)
        editor.text = #"{"_id": 1, "a": 1}"#
        guard case .invalid(let identity) = editor.check else { throw Failure("The _id cannot change.") }
        #expect(identity.message.hasPrefix("The _id of a document cannot change."))
        editor.text = #"{"$set": {"a": 1}}"#
        guard case .invalid(let update) = editor.check else { throw Failure("It is not a document.") }
        #expect(update.message.contains("$set"))
        for text in ["", "[1]", #"{"a": 1, "a": 2}"#, "{", String(repeating: "[", count: 50_000)] {
            editor.text = text
            try await until { editor.check != .checking }
            #expect(!editor.canKeep)
        }
        fixture.workspace.perform(.saveChanges)
        editor.cancel()
        #expect(table.documentEditor == nil)
        #expect(table.unsavedChangeCount == 0)
    }

    @Test func aDocumentWithoutItsIdentityKeepsIt() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":7,"a":1}"#]))
        let editor = try edit(0, fixture, table)
        editor.text = "{a: NumberLong(2)}"
        fixture.edit { editor.keep() }
        #expect(table.shownDocuments == [#"{"_id":7,"a":{"$numberLong":"2"}}"#])
        #expect(table.content.rows[0] == [.int(7), .int(2)])
    }

    @Test func aFieldWithoutAColumnIsAChangeToo() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":7,"a":1}"#]))
        let editor = try edit(0, fixture, table)
        editor.text = #"{"_id": 7, "a": 1, "b": true}"#
        fixture.edit { editor.keep() }
        #expect(table.unsavedChangeCount == 1)
        #expect(table.content.rowStatus == [0: .edited])
        #expect(table.content.editedCells.isEmpty)
        let review = try await fixture.review(table)
        #expect(review.changes.changes == [.replaceDocument(identity: ["_id": .json("7")], json: #"{"_id":7,"a":1,"b":true}"#)])
        review.save()
        try await until { table.review == nil && !table.isLoading }
        #expect(table.content.columns.map(\.name) == ["_id", "a", "b"])
    }

    @Test func goingBackToTheOriginalIsNoChange() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":7,"a":{"$numberLong":"1"}}"#]))
        try edit(0, fixture, table).keep("{_id: 7, a: 1}", in: fixture)
        #expect(table.unsavedChangeCount == 1)
        #expect(table.content.editedCells.isEmpty)
        try edit(0, fixture, table).keep("{_id: 7, a: NumberLong(1)}", in: fixture)
        #expect(table.unsavedChangeCount == 0)
    }

    @Test func documentsAreAddedDuplicatedAndDeleted() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":1,"a":"x"}"#, #"{"_id":2,"a":"y"}"#]))
        let editor = try edit(nil, fixture, table)
        #expect(editor.isNew)
        editor.keep(#"{a: "new", at: ISODate("2026-01-02")}"#, in: fixture)
        #expect(table.selection.rows == [2])
        select(0, in: table)
        fixture.edit { fixture.workspace.perform(.duplicateRows) }
        #expect(table.shownDocuments.last == #"{"a":"x"}"#)
        select(1, in: table)
        fixture.edit { fixture.workspace.perform(.deleteRows) }
        #expect(table.staged.summary == StagedRows.Summary(inserted: 2, updated: 0, deleted: 1))
        // A new document can still change before it is saved.
        let again = try edit(3, fixture, table)
        #expect(again.isNew)
        again.keep(#"{a: "copy"}"#, in: fixture)
        let review = try await fixture.review(table)
        #expect(review.changes.changes == [.delete(identity: ["_id": .json("2")]), .insertDocument(json: #"{"a":"new","at":{"$date":"2026-01-02T00:00:00Z"}}"#), .insertDocument(json: #"{"a":"copy"}"#)])
        table.cancelReview()
        for expected in [#"{"a":"x"}"#, #"{"a":"x"}"#] {
            fixture.undo.undo()
            #expect(table.shownDocuments[3] == expected)
        }
        #expect(table.staged.summary.deleted == 0)
        fixture.undo.undo()
        fixture.undo.undo()
        #expect(table.unsavedChangeCount == 0)
    }

    @Test func aConflictSavesNothingAndKeepsTheChanges() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":1,"a":"x"}"#]))
        try edit(0, fixture, table).keep(#"{_id: 1, a: "z"}"#, in: fixture)
        fixture.server.state.withLock { $0.databases["shop"]?[0].setDocuments([]) }
        let review = try await fixture.review(table)
        review.save()
        try await until { !review.isSaving }
        guard case .failed(let failure) = review.phase else { throw Failure("It should have failed.") }
        #expect(failure.message.contains("did not find its document"))
        #expect(table.unsavedChangeCount == 1)
    }

    @Test func copyingAndExportingUseTheWholeDocuments() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":1,"a":{"b":[1,2]}}"#]))
        fixture.edit { fixture.workspace.perform(.duplicateRows) }
        select(0, in: table)
        fixture.edit { fixture.workspace.perform(.duplicateRows) }
        table.select(GridSelection(rows: [0, 1]))
        fixture.workspace.perform(.copy(.json))
        #expect(fixture.clipboard.text?.contains(#"{"a":{"b":[1,2]}}"#) == true)
        fixture.workspace.perform(.export)
        #expect(table.export?.page.documents?.count == table.content.rows.count)
    }

    // MARK: Rules

    @Test func viewsAndReadOnlyConnectionsAreOnlyRead() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":1}"#], name: "summary", kind: .view))
        select(0, in: table)
        #expect(table.editBlocker == .kind(.view))
        #expect(!fixture.workspace.canPerform(.edit))
        #expect(fixture.workspace.canPerform(.showDocuments))
        let (other, customers) = try await self.fixture(safeMode: .readOnly)
        select(0, in: customers)
        for command in [WorkspaceCommand.edit, .addRow, .duplicateRows, .deleteRows] { #expect(!other.workspace.canPerform(command)) }
    }

    /// Opens the editor of the second document, and puts these ones on the server before the answer to a refresh arrives.
    private func editing(_ documents: [String], in table: FakeTable) async throws -> (Fixture, TableTabModel, DocumentEditor) {
        let (fixture, tab) = try await fixture(table)
        let slow = fixture.server.hold(.browse)
        fixture.server.state.withLock { $0.databases["shop"]?[0].setDocuments(documents) }
        fixture.workspace.perform(.refresh)
        try await until { fixture.server.calls(.browse) == 2 }
        let editor = try edit(1, fixture, tab)
        slow.open()
        try await until { !tab.isLoading }
        return (fixture, tab, editor)
    }

    @Test func rowsThatArriveUnderTheEditorDoNotLoseItsText() async throws {
        let (fixture, table, editor) = try await editing([#"{"_id":2,"a":1}"#, #"{"_id":3,"a":1}"#], in: .collection([#"{"_id":1,"a":1}"#, #"{"_id":2,"a":1}"#]))
        #expect(table.documentEditor === editor)
        editor.keep("{_id: 2, a: 5}", in: fixture)
        #expect(table.documentEditor == nil && table.alert == nil)
        // It moved to the first row.
        #expect(table.staged.changes == [.replaceDocument(identity: ["_id": .json("2")], json: #"{"_id":2,"a":5}"#)])
        #expect(table.content.rowStatus == [0: .edited])
        #expect(table.selection.rows == [0])
    }

    @Test(arguments: [[#"{"_id":1,"a":1}"#, #"{"_id":2,"a":7}"#], [#"{"_id":1,"a":1}"#, #"{"_id":3,"a":1}"#], [#"{"_id":1,"a":1}"#]])
    func aDocumentThatChangedUnderTheEditorIsNotReplacedAndItsTextStays(_ documents: [String]) async throws {
        let (fixture, table, editor) = try await editing(documents, in: .collection([#"{"_id":1,"a":1}"#, #"{"_id":2,"a":1}"#]))
        editor.keep("{_id: 2, a: 5}", in: fixture)
        #expect(table.documentEditor === editor)
        #expect(editor.conflict != nil && editor.text == "{_id: 2, a: 5}")
        #expect(table.staged.isEmpty)
        editor.cancel()
        #expect(table.documentEditor == nil)
    }

    @Test func aFieldThatDoesNotChangeKeepsItsCell() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":7,"name":"a","born":{"$date":{"$numberLong":"-152668800000"}}}"#]))
        #expect(table.content.rows[0][2] == .temporal("1965-03-01T00:00:00Z"))
        try edit(0, fixture, table).keep(#"{_id: 7, name: "b", born: ISODate("1965-03-01")}"#, in: fixture)
        #expect(table.content.editedCells == [GridCell(row: 0, column: 1)])
        #expect(table.content.rows[0] == [.int(7), .text("b"), .temporal("1965-03-01T00:00:00Z")])
        // The driver can have another way to write a value, and that is not an edit either.
        var rows = StagedRows(loaded: [[.int(7), .text("as the driver says")]], columns: ["_id", "x"].map { ColumnInfo(name: $0, typeName: "", kind: .other) }, identity: ["_id"], documents: [#"{"_id":7,"x":1}"#])
        rows.replace(0, with: try MongoDocument(extendedJSON: #"{"_id":7,"x":1,"y":2}"#))
        #expect(rows.editedCells.isEmpty && rows.summary.updated == 1)
    }

    @Test func theInspectorTellsAMissingFieldFromANull() async throws {
        let (_, table) = try await fixture(.collection([#"{"_id":1,"a":null}"#, #"{"_id":2,"b":1}"#]))
        select(0, in: table)
        #expect(table.inspectedRow?.fields.map(\.isAbsent) == [false, false, true])
        select(1, in: table)
        #expect(table.inspectedRow?.fields.map(\.isAbsent) == [false, true, false])
    }

    @Test func aBinaryValueIsFilteredWithItsKind() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":1,"a":{"$binary":{"base64":"AQI=","subType":"80"}}}"#]))
        table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
        fixture.workspace.perform(.filterByValue)
        #expect(table.filter.conditions.map(\.value) == [#"BinData(128, "AQI=")"#])
    }

    @Test func aVeryLongDocumentIsNotOpenedInTheEditor() async throws {
        let (fixture, table) = try await fixture(.collection([#"{"_id":1,"a":"\#(String(repeating: "x", count: DocumentEditor.maximumLength))"}"#]))
        select(0, in: table)
        fixture.workspace.perform(.edit)
        #expect(table.documentEditor == nil)
        #expect(table.alert != nil)
    }

    // MARK: Text

    @Test func theCellsAreTheOnesOfTheDriver() throws {
        let document = try MongoDocument(extendedJSON: #"{"a": 1, "b": 2.0, "c": {"$numberDecimal": "1.10"}, "d": {"$date": "2026-01-02T03:04:05.006Z"}, "e": {"$date": {"$numberLong": "-99999999999999"}}, "f": UUID("01234567-89ab-cdef-0123-456789abcdef"), "g": [1, 2], "h": null, "i": {"$oid": "65f1a0b2c3d4e5f6a7b80001"}}"#)
        let columns = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "none"].map { ColumnInfo(name: $0, typeName: "", kind: .other) }
        let dates: [(Int64, String)] = [(-62_135_596_800_000, "0001-01-01T00:00:00Z"), (-1, "1969-12-31T23:59:59.999Z"), (-14_182_940_000, "1969-07-20T20:17:40Z"), (-11_676_096_000_000, "1600-01-01T00:00:00Z"), (0, "1970-01-01T00:00:00Z"), (253_402_300_799_999, "9999-12-31T23:59:59.999Z")]
        for (milliseconds, text) in dates { #expect(DBValue(MongoValue.date(milliseconds: milliseconds)) == .temporal(text)) }
        #expect(document.cells(for: columns) == [.int(1), .double(2), .decimal("1.10"), .temporal("2026-01-02T03:04:05.006Z"), .json(#"{"$date":{"$numberLong":"-99999999999999"}}"#), .text("01234567-89ab-cdef-0123-456789abcdef"), .json("[1,2]"), .null, .text("65f1a0b2c3d4e5f6a7b80001"), .null])
    }

    @Test func aPreviewStopsAtSomeLines() async {
        let long = "{\((0..<100).map { #""field\#($0)": \#($0)"# }.joined(separator: ", "))}"
        let previews = await DocumentPreview.previews(of: [#"{"a": 1}"#, long, "not JSON", #"{"a":"\#(String(repeating: "x", count: 300_000))"}"#])
        #expect(String(previews[0].text.characters) == "{\n  \"a\": 1\n}")
        #expect(previews[0].isWhole)
        #expect(previews[1].hiddenLineCount == 102 - DocumentPreview.shortLineCount)
        #expect(String(previews[2].text.characters) == "not JSON")
        #expect(previews[3].text.characters.count == 2_000 && !previews[3].isWhole)
        #expect(DocumentPreview(long, id: 1, lineCount: DocumentPreview.longLineCount).isWhole)
    }

    // MARK: Results of a query

    @Test func theResultsOfAQueryCanBeSeenAsJSON() async throws {
        let (fixture, _) = try await fixture()
        let set = ResultSet(columns: [ResultColumn(name: "_id")], rows: [[.int(1)]], documents: [#"{"_id":1}"#])
        fixture.server.answer("db.a.find()", set)
        fixture.server.answer("db.a.countDocuments()", ResultSet(columns: [ResultColumn(name: "count")], rows: [[.int(1)]]))
        let query = try await fixture.query("db.a.find()")
        #expect(!fixture.workspace.canPerform(.showDocuments))
        try await fixture.run(query)
        fixture.workspace.perform(.showDocuments)
        #expect(query.showsDocuments)
        #expect(!fixture.workspace.canPerform(.showDocuments))
        fixture.workspace.perform(.showData)
        #expect(!query.showsDocuments)
        query.text = "db.a.countDocuments()"
        try await fixture.run(query)
        #expect(!fixture.workspace.canPerform(.showDocuments))
    }
}

private extension DocumentEditor {
    /// Writes the document and accepts it.
    func keep(_ text: String, in fixture: Fixture) {
        self.text = text
        fixture.edit { keep() }
    }
}
