import AppKit
import DBCore
import DBDesign
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// The whole window, never shown, driven through its real views.
extension WindowTests {
    @MainActor @Suite
    struct InteractionTests {
        private func window(_ fixture: Fixture) async throws -> NSWindow {
            let window = try await NSWindow.hidden(fixture)
            // The window has its own, which the view has already set.
            fixture.workspace.context.undoManager?.groupsByEvent = true
            return window
        }

        private func grid(_ window: NSWindow) throws -> NSTableView {
            // The sidebar is a table too.
            try window.view(NSTableView.self, named: "Rows of users")
        }

        private func type(_ text: String, in window: NSWindow) { (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: 0, length: Int.max / 2)) }

        /// Opens the editor of the email of the first row.
        private func editEmail(_ fixture: Fixture, _ table: TableTabModel, _ window: NSWindow) async throws -> NSTableView {
            let grid = try grid(window)
            window.makeFirstResponder(grid)
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
            try await Task.sleep(for: .milliseconds(60))
            try window.press("\r", code: 36)
            #expect(window.firstResponder is NSTextView)
            return grid
        }

        @Test func savingTakesTheCellThatIsBeingEdited() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            let window = try await window(fixture)
            let grid = try await editEmail(fixture, table, window)
            type("typed@example.com", in: window)
            fixture.workspace.context.undoManager?.beginUndoGrouping()
            fixture.workspace.perform(.discardChanges)
            #expect(table.unsavedChangeCount == 0)
            fixture.workspace.perform(.showStructure)
            fixture.workspace.context.undoManager?.endUndoGrouping()
            #expect(table.content.rows[0][1] == .text("typed@example.com"))
            #expect(window.firstResponder === grid)
        }

        @Test func aCellWithAnInvalidValueStopsTheCommand() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            let window = try await window(fixture)
            window.makeFirstResponder(try grid(window))
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 4)))
            try await Task.sleep(for: .milliseconds(60))
            try window.press("\r", code: 36)
            type("seven", in: window)
            fixture.workspace.perform(.showStructure)
            #expect(table.face == .data)
            #expect(window.firstResponder is NSTextView)
            #expect(table.unsavedChangeCount == 0)
        }

        @Test func leavingAFieldOfTheInspectorKeepsItsText() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            let window = try await window(fixture)
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
            try await Task.sleep(for: .milliseconds(150))
            let field = try #require(window.contentView?.views(NSTextField.self).first { $0.isEditable && $0.stringValue == "ana.perez1@example.com" })
            window.makeFirstResponder(field)
            // SwiftUI notices the focus in its next update, long before a person can type.
            try await Task.sleep(for: .milliseconds(100))
            #expect(table.drafts.isEmpty)
            (window.firstResponder as? NSTextView)?.insertText("inspector@example.com", replacementRange: NSRange(location: 0, length: field.stringValue.utf16.count))
            try await until { table.drafts.texts[1] == "inspector@example.com" }
            window.makeFirstResponder(nil)
            try await until { table.content.rows[0][1] == .text("inspector@example.com") }
            #expect(table.drafts.isEmpty)
        }

        /// The email of the first row, in the inspector.
        private func focusInspector(_ table: TableTabModel, _ window: NSWindow) async throws {
            table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
            try await Task.sleep(for: .milliseconds(150))
            window.makeFirstResponder(try #require(window.contentView?.views(NSTextField.self).first { $0.isEditable && $0.stringValue == "ana.perez1@example.com" }))
            try await Task.sleep(for: .milliseconds(100))
        }

        /// As the application does: first the views of the window, and then the menu, whose command has the same keys.
        private func pressCommandDelete(_ fixture: Fixture, _ window: NSWindow) throws {
            if !window.performKeyEquivalent(with: try window.keyEvent("\u{7F}", code: 51, .command)) { fixture.workspace.perform(.deleteRows) }
        }

        @Test func commandDeleteClearsTheTextAndNotTheRow() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            let window = try await window(fixture)
            _ = try await editEmail(fixture, table, window)
            let cell = try #require(window.firstResponder as? NSTextView)
            cell.setSelectedRange(NSRange(location: cell.string.utf16.count, length: 0))
            try pressCommandDelete(fixture, window)
            #expect(cell.string.isEmpty && window.firstResponder === cell)
            try window.press("\u{1B}", code: 53)
            #expect(table.staged.isEmpty)

            try await focusInspector(table, window)
            let field = try #require(window.firstResponder as? NSTextView)
            field.setSelectedRange(NSRange(location: 3, length: 0))
            try pressCommandDelete(fixture, window)
            #expect(field.string == ".perez1@example.com")
            #expect(table.staged.isEmpty)
            field.doCommand(by: #selector(NSResponder.cancelOperation))

            let search = try #require(window.contentView?.views(NSSearchField.self).first)
            window.makeFirstResponder(search)
            type("ord", in: window)
            try pressCommandDelete(fixture, window)
            #expect(search.stringValue.isEmpty && table.staged.isEmpty)

            // In the grid itself it is still the command.
            window.makeFirstResponder(try grid(window))
            fixture.workspace.context.undoManager?.beginUndoGrouping()
            try pressCommandDelete(fixture, window)
            fixture.workspace.context.undoManager?.endUndoGrouping()
            #expect(table.staged.summary == StagedRows.Summary(deleted: 1))
        }

        /// Rows that arrive while a cell is open, when the first row is not there any more.
        private func editing(_ request: (Fixture, TableTabModel) async throws -> Void, thenRemoving count: Int, _ body: (Fixture, TableTabModel, NSWindow) async throws -> Void) async throws {
            let fixture = try Fixture(FakeServer([.users(30)]), rowsPerPage: 10)
            let table = try await fixture.open()
            let window = try await window(fixture)
            let slow = fixture.server.hold(.browse), calls = fixture.server.calls(.browse)
            try await request(fixture, table)
            try await until { fixture.server.calls(.browse) == calls + 1 }
            fixture.server.setRows(Array(fixture.server.rows(of: "users").dropFirst(count)), of: "users")
            window.makeFirstResponder(try grid(window))
            table.select(GridSelection(rows: [4], cell: GridCell(row: 4, column: 7)))
            try await Task.sleep(for: .milliseconds(60))
            try window.press("\r", code: 36)
            type("VIP customer", in: window)
            slow.open()
            try await Task.sleep(for: .milliseconds(200))
            try await body(fixture, table, window)
        }

        @Test func anOpenCellNeverBecomesTheOneOfAnotherRow() async throws {
            try await editing({ fixture, _ in fixture.workspace.perform(.refresh) }, thenRemoving: 1) { _, table, window in
                // The user is still writing, so the rows wait.
                #expect(window.firstResponder is NSTextView && table.content.rows[4][0] == .int(5))
                try window.press("\r", code: 36)
                try await until { !table.isLoading }
                #expect(table.content.rows[3][0] == .int(5))
                #expect(table.staged.changes == [.update(identity: ["id": .int(5)], values: ["notes": .text("VIP customer")])])
            }
        }

        @Test func aCellThatIsCancelledLetsTheRowsIn() async throws {
            try await editing({ fixture, _ in fixture.workspace.perform(.nextPage) }, thenRemoving: 0) { _, table, window in
                try window.press("\u{1B}", code: 53)
                try await until { !table.isLoading }
                #expect(table.page?.range == 10..<20 && table.staged.isEmpty)
            }
        }

        @Test func aTableInTheBackgroundDoesNotWait() async throws {
            let fixture = try Fixture(FakeServer([.users(), .users(3, name: "orders")]))
            let orders = try await fixture.open("orders")
            let table = try await fixture.open()
            let window = try await window(fixture)
            _ = try await editEmail(fixture, table, window)
            orders.perform(.refresh)
            try await until { !orders.isLoading }
            #expect(window.firstResponder is NSTextView)
        }

        @Test func anOpenCellWithTextCountsBeforeClosing() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            let window = try await window(fixture)
            _ = try await editEmail(fixture, table, window)
            // To open it is not to change it.
            #expect(fixture.workspace.unsavedChangeCount == 0 && !fixture.workspace.canPerform(.saveChanges))
            type("typed@example.com", in: window)
            #expect(fixture.workspace.unsavedChangeCount == 1)
            #expect(fixture.workspace.closingQuestion?.action == "Discard changes")
            #expect(fixture.workspace.canPerform(.saveChanges))
            try window.press("\u{1B}", code: 53)
            #expect(fixture.workspace.unsavedChangeCount == 0 && fixture.workspace.closingQuestion == nil)
            _ = try await editEmail(fixture, table, window)
            type("typed@example.com", in: window)
            try window.press("\r", code: 36)
            #expect(fixture.workspace.unsavedChangeCount == 1 && !fixture.workspace.context.hasTextInCellEditor)
        }

        @Test func undoOfTheWindowReachesTheTable() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            let window = try await window(fixture)
            let undo = try #require(window.undoManager)
            #expect(fixture.workspace.context.undoManager === undo)
            undo.beginUndoGrouping()
            table.addRow()
            undo.endUndoGrouping()
            #expect(undo.canUndo)
            undo.undo()
            #expect(table.unsavedChangeCount == 0)
        }
    }
}

/// Queries and Open Quickly from the keyboard.
extension WindowTests {
    @MainActor @Suite
    struct QueryInteractionTests {
        @Test func theEditorHasTheFocusAndRunsWithCommandReturn() async throws {
            let fixture = try Fixture()
            let query = try await fixture.query()
            let window = try await NSWindow.hidden(fixture)
            let editor = try window.view(NSTextView.self, named: "Query")
            #expect(window.firstResponder === editor)
            editor.insertText("SELECT * FROM users;\nSELECT 1", replacementRange: editor.selectedRange())
            #expect(query.text == "SELECT * FROM users;\nSELECT 1")
            #expect(window.performKeyEquivalent(with: try window.keyEvent("\r", code: 36, .command)))
            try await until { query.results.count == 1 && query.phase == .idle }
            #expect(fixture.server.executed.map(\.text) == ["SELECT 1"])
            #expect(window.performKeyEquivalent(with: try window.keyEvent("\r", code: 36, [.command, .shift])))
            try await until { query.results.count == 2 && query.phase == .idle }
            // The user goes on writing where they were, and reaches the rows with the keyboard too.
            #expect(window.firstResponder === editor)
            try await Task.sleep(for: .milliseconds(100))
            for _ in 0..<20 where (window.firstResponder as? NSTableView)?.accessibilityLabel() != "Rows of SELECT" { window.selectNextKeyView(nil) }
            #expect((window.firstResponder as? NSTableView)?.accessibilityLabel() == "Rows of SELECT")
        }

        @Test func openQuicklyTakesTheFocusAndGivesItBack() async throws {
            let fixture = try Fixture(FakeServer([.users(), .users(3, name: "orders")]))
            let query = try await fixture.query("SELECT 1")
            let window = try await NSWindow.hidden(fixture)
            let editor = try window.view(NSTextView.self, named: "Query")
            fixture.workspace.perform(.openQuickly)
            try await until { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
            // Esc closes it at once, also with text.
            (window.firstResponder as? NSTextView)?.insertText("ord", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(fixture.workspace.palette?.query == "ord")
            try window.press("\u{1B}", code: 53)
            #expect(fixture.workspace.palette == nil)
            try await until { window.firstResponder === editor }
            #expect(query.text == "SELECT 1")
        }

        @Test func openQuicklyWorksWithTheArrowsAndReturn() async throws {
            let fixture = try Fixture(FakeServer([.users(), .users(3, name: "orders"), .users(3, name: "order_items")]))
            try await fixture.start()
            let window = try await NSWindow.hidden(fixture)
            fixture.workspace.perform(.openQuickly)
            try await until { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
            (window.firstResponder as? NSTextView)?.insertText("ord", replacementRange: NSRange(location: NSNotFound, length: 0))
            try window.press("\u{F701}", code: 125)
            #expect(fixture.workspace.palette?.selection == 1)
            let expected = fixture.workspace.palette?.items[1].title
            try window.press("\r", code: 36)
            #expect(fixture.workspace.palette == nil)
            #expect(fixture.workspace.selectedTab?.model.title == expected)
        }
    }
}
