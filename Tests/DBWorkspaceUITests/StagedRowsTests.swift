import DBCore
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

struct StagedRowsTests {
    private let table = FakeTable.users(4)
    private var rows: StagedRows { StagedRows(loaded: table.rows, columns: FakeTable.userColumns, identity: ["id"]) }

    @Test func anEditIsShownAndSentWithTheOriginalKey() {
        var rows = rows
        rows.set(.text("new@example.com"), at: GridCell(row: 1, column: 1))
        rows.set(.int(99), at: GridCell(row: 1, column: 0))
        #expect(rows.shownRows[1][1] == .text("new@example.com"))
        #expect(rows.shownRows[0] == table.rows[0])
        #expect(rows.rowStatus == [1: .edited])
        #expect(rows.editedCells == [GridCell(row: 1, column: 1), GridCell(row: 1, column: 0)])
        #expect(rows.changes == [.update(identity: ["id": .int(2)], values: ["email": .text("new@example.com"), "id": .int(99)])])
    }

    @Test func writingTheOriginalValueRemovesTheChange() {
        var rows = rows
        rows.set(.text("x"), at: GridCell(row: 0, column: 1))
        rows.set(table.rows[0][1], at: GridCell(row: 0, column: 1))
        #expect(rows.isEmpty)
        // What the parser gives for the text of an integer, against a decimal from the server.
        rows.set(.int(12), at: GridCell(row: 0, column: 4))
        #expect(!rows.isEmpty)
        rows.set(.decimal("12.50"), at: GridCell(row: 0, column: 4))
        #expect(rows.isEmpty)
    }

    @Test func emptyTextIsNotNull() {
        var rows = rows
        rows.set(.null, at: GridCell(row: 0, column: 7))
        #expect(rows.shownRows[0][7] == .null)
        rows.set(.text(""), at: GridCell(row: 0, column: 7))
        #expect(rows.changes == [.update(identity: ["id": .int(1)], values: ["notes": .text("")])])
    }

    @Test func aNewRowSendsOnlyWhatTheUserWrote() {
        var rows = rows
        let new = rows.insert()
        #expect(new == 4)
        #expect(rows.shownRows[4] == Array(repeating: .null, count: 9))
        rows.set(.text("a@b.c"), at: GridCell(row: new, column: 1))
        rows.set(.null, at: GridCell(row: new, column: 4))
        #expect(rows.editedCells == [GridCell(row: 4, column: 1), GridCell(row: 4, column: 4)])
        #expect(rows.changes == [.insert(values: ["email": .text("a@b.c"), "balance": .null])])
        rows.revert(GridCell(row: new, column: 4))
        #expect(rows.changes == [.insert(values: ["email": .text("a@b.c")])])
    }

    @Test func aCopyLeavesTheIdentityToTheServer() throws {
        var rows = rows
        rows.set(.text("edited"), at: GridCell(row: 2, column: 7))
        let duplicate = rows.duplicate(2)
        let copy = try #require(duplicate)
        #expect(rows.shownRows[copy][0] == .null)
        #expect(rows.shownRows[copy][7] == .text("edited"))
        let missing = rows.duplicate(17)
        #expect(missing == nil)
    }

    @Test func deletingSkipsTheEditsOfThatRowAndDropsNewOnes() {
        var rows = rows
        rows.set(.text("x"), at: GridCell(row: 1, column: 1))
        rows.insert([1: .text("first")])
        rows.insert([1: .text("second")])
        rows.delete([1, 4])
        #expect(rows.summary == .init(inserted: 1, updated: 0, deleted: 1))
        #expect(rows.shownRows.count == 5)
        #expect(rows.shownRows[4][1] == .text("second"))
        #expect(rows.changes == [.delete(identity: ["id": .int(2)]), .insert(values: ["email": .text("second")])])
        rows.restore([1])
        #expect(rows.summary == .init(inserted: 1, updated: 1, deleted: 0))
    }

    @Test func aDeletedRowTakesNoEdits() {
        var rows = rows
        rows.delete([0])
        rows.set(.text("x"), at: GridCell(row: 0, column: 1))
        #expect(rows.summary == .init(inserted: 0, updated: 0, deleted: 1))
    }

    @Test func deletesGoFirstAndInsertsLast() {
        var rows = rows
        rows.insert([0: .int(3)])
        rows.set(.text("x"), at: GridCell(row: 0, column: 1))
        rows.delete([2])
        #expect(rows.changes == [
            .delete(identity: ["id": .int(3)]), .update(identity: ["id": .int(1)], values: ["email": .text("x")]), .insert(values: ["id": .int(3)]),
        ])
    }

    @Test func rowsShorterThanTheColumnsAndCellsOutsideAreHarmless() {
        var rows = StagedRows(loaded: [[.int(1)]], columns: FakeTable.userColumns, identity: ["id"])
        rows.set(.text("x"), at: GridCell(row: 7, column: 1))
        rows.set(.text("x"), at: GridCell(row: 0, column: 70))
        rows.revert(GridCell(row: 9, column: 9))
        rows.delete([12])
        #expect(rows.isEmpty)
        rows.set(.text("x"), at: GridCell(row: 0, column: 1))
        #expect(rows.shownRows == [[.int(1)]])
    }

    @Test func afterSavingTheDeletedRowsAreGone() {
        var rows = rows
        rows.set(.text("x"), at: GridCell(row: 0, column: 1))
        rows.delete([1])
        rows.insert([1: .text("new")])
        #expect(rows.saved.loaded.map { $0[1] } == [.text("x"), table.rows[2][1], table.rows[3][1], .text("new")])
        #expect(rows.saved.isEmpty)
    }
}
