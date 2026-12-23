import AppKit
import DBCore
import DBDesign
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Keys and documents from the keyboard.
extension WindowTests {
    @MainActor @Suite
    struct KeyInteractionTests {
        private let down: (String, UInt16) = ("\u{F701}", 125), right: (String, UInt16) = ("\u{F703}", 124)

        @Test func theArrowsWalkTheTreeAndShowTheKeys() async throws {
            let fixture = try await Fixture.keys(.keys(["a": .text("1"), "b": .text("2"), "user:1": .text("3"), "user:2": .text("4")]))
            let window = try await NSWindow.hidden(fixture)
            let list = try #require(window.contentView?.views(NSTableView.self).first)
            window.makeFirstResponder(list)
            try window.press(down.0, code: down.1)
            try await until { fixture.workspace.selectedTab?.key?.title == "a" }
            try window.press(down.0, code: down.1)
            try await until { fixture.workspace.selectedTab?.key?.title == "b" }
            #expect(fixture.workspace.tabs.count == 1)
            #expect(window.firstResponder === list)
            // A group opens with the right arrow, and has no tab.
            try window.press(down.0, code: down.1)
            try await Task.sleep(for: .milliseconds(100))
            try window.press(right.0, code: right.1)
            try await until { fixture.keys.expandedGroups == ["user"] }
            #expect(fixture.workspace.selectedTab?.key?.title == "b")
            try await Task.sleep(for: .milliseconds(100))
            try window.press(down.0, code: down.1)
            try await until { fixture.workspace.selectedTab?.key?.title == "user:1" }
            // Left goes to the group and then closes it.
            let left = ("\u{F702}", UInt16(123)), up = ("\u{F700}", UInt16(126))
            try window.press(left.0, code: left.1)
            try await until { fixture.keys.selectedGroup == "user" }
            try await Task.sleep(for: .milliseconds(100))
            try window.press(left.0, code: left.1)
            try await until { fixture.keys.expandedGroups.isEmpty }
            try await Task.sleep(for: .milliseconds(100))
            try window.press(up.0, code: up.1)
            try await until { fixture.workspace.selectedTab?.key?.title == "b" }
            #expect(fixture.keys.selectedGroup == nil)
        }

        @Test func returnSearchesTheServer() async throws {
            let fixture = try await Fixture.keys()
            let window = try await NSWindow.hidden(fixture)
            let field = try #require(window.contentView?.views(NSSearchField.self).first)
            window.makeFirstResponder(field)
            (window.firstResponder as? NSTextView)?.insertText("cart", replacementRange: NSRange(location: 0, length: 0))
            try await until { fixture.keys.isSearchPending }
            try window.press("\r", code: 36)
            try await until { fixture.keys.search == "cart" && !fixture.keys.isLoading }
            #expect(fixture.keys.count == 6)
        }

        @Test func aFieldIsWrittenInItsCellAndConfirmedInTheSheet() async throws {
            let fixture = try await Fixture.keys()
            let key = try await fixture.openKey("feature:flags")
            let window = try await NSWindow.hidden(fixture)
            window.makeFirstResponder(try window.view(NSTableView.self, named: "Fields of feature:flags"))
            key.selection = GridSelection(rows: [1], cell: GridCell(row: 1, column: 1))
            try await Task.sleep(for: .milliseconds(60))
            try window.press("\r", code: 36)
            (window.firstResponder as? NSTextView)?.insertText("0", replacementRange: NSRange(location: 0, length: 1))
            try window.press("\r", code: 36)
            let change = try fixture.question()
            #expect(change.fieldValue == "0")
            #expect(fixture.server.mutations.isEmpty)
        }

        @Test func anOpenFieldNeverBecomesAnotherOne() async throws {
            let fixture = try await Fixture.keys()
            let key = try await fixture.openKey("feature:flags")
            let window = try await NSWindow.hidden(fixture)
            let slow = fixture.server.hold(.readKey), calls = fixture.server.calls(.readKey)
            fixture.workspace.perform(.refresh)
            try await until { fixture.server.calls(.readKey) == calls + 1 }
            fixture.server.setKey("feature:flags", .hash([("a", "1"), ("new-checkout", "1"), ("dark-mode", "1")]))
            window.makeFirstResponder(try window.view(NSTableView.self, named: "Fields of feature:flags"))
            key.selection = GridSelection(rows: [1], cell: GridCell(row: 1, column: 1))
            try await Task.sleep(for: .milliseconds(60))
            try window.press("\r", code: 36)
            (window.firstResponder as? NSTextView)?.insertText("0", replacementRange: NSRange(location: 0, length: 1))
            slow.open()
            try await Task.sleep(for: .milliseconds(200))
            #expect(key.isLoading && window.firstResponder is NSTextView)
            try window.press("\r", code: 36)
            #expect(try fixture.question().kind == .field(name: .text("dark-mode"), old: .text("1")))
            try await until { !key.isLoading }
            #expect(key.content.rows[2][0] == .text("dark-mode"))
        }

        @Test func theValueIsWrittenWithoutCorrections() async throws {
            let fixture = try await Fixture.keys()
            let key = try await fixture.openKey("config:maintenance")
            fixture.workspace.perform(.edit)
            let window = try await NSWindow.hidden(fixture)
            let editor = try window.view(NSTextView.self, named: "Value")
            try await until { window.firstResponder === editor }
            #expect(!editor.isAutomaticQuoteSubstitutionEnabled && !editor.isAutomaticDashSubstitutionEnabled && !editor.isAutomaticTextReplacementEnabled && !editor.isRichText)
            editor.selectAll(nil)
            editor.insertText("\"on\" -- now", replacementRange: editor.selectedRange())
            #expect(key.draft == "\"on\" -- now")
            editor.undoManager?.undo()
            #expect(editor.string == "off")
            try await until { key.draft == "off" }
            #expect(fixture.workspace.context.undoManager !== editor.undoManager)
        }

        @Test func theArrowsWalkTheDocuments() async throws {
            let fixture = try Fixture(FakeServer([.customers()]), engine: .mongodb)
            let table = try await fixture.open("customers")
            fixture.workspace.perform(.showDocuments)
            let window = try await NSWindow.hidden(fixture)
            // The list of collections comes first.
            let list = try #require(window.contentView?.views(NSTableView.self).last { $0.numberOfRows == 6 })
            window.makeFirstResponder(list)
            for expected in [IndexSet([0]), [1]] {
                try window.press(down.0, code: down.1)
                try await until { table.selection.rows == expected }
            }
            #expect(table.inspectedRow?.number == 2)
        }

        /// Without groups, every key is a row.
        @Test func aFlatListOfManyKeysIsStillFast() async throws {
            let server = FakeServer.keys(Dictionary(uniqueKeysWithValues: (0..<20_000).map { ("session_\($0)", .text("1", ttl: .seconds($0 + 10))) }))
            let fixture = try await Fixture.keys(server)
            fixture.keys.loadAll()
            try await until { !fixture.keys.isLoading }
            #expect(fixture.keys.count == 20_000)
            let start = ContinuousClock.now
            let window = try await NSWindow.hidden(fixture)
            let list = try #require(window.contentView?.views(NSTableView.self).first)
            window.makeFirstResponder(list)
            for _ in 0..<5 {
                try window.press(down.0, code: down.1)
                try await Task.sleep(for: .milliseconds(30))
            }
            try await until { fixture.workspace.selectedTab?.key?.loaded != nil }
            #expect(ContinuousClock.now - start < .seconds(6))
        }

        @Test func aPageOfDocumentsIsShownSoon() async throws {
            let fixture = try Fixture(FakeServer([.customers(1_000)]), engine: .mongodb, rowsPerPage: 1_000)
            let table = try await fixture.open("customers")
            fixture.workspace.perform(.showDocuments)
            let start = ContinuousClock.now
            let window = try await NSWindow.hidden(fixture)
            try await until { window.contentView?.views(NSTableView.self).contains { $0.numberOfRows == 1_000 } == true }
            table.select(GridSelection(rows: [3], cell: GridCell(row: 3, column: 1)))
            fixture.workspace.perform(.edit)
            let editor = try #require(table.documentEditor)
            editor.text = editor.text.replacing("active", with: "closed")
            editor.keep()
            try await Task.sleep(for: .milliseconds(100))
            #expect(ContinuousClock.now - start < .seconds(6))
        }
    }
}
