import AppKit
import DBCore
import DBDesign
import DBLanguage
import DBStore
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Lists that have the keyboard draw the selected row over the accent colour, where the colours of this app cannot be read.
extension WindowTests {
    @MainActor @Suite
    struct FocusedRowTests {
        /// Gives the focus to a list and walks to one of its rows with the arrows.
        private func select(_ row: Int, of list: NSTableView, in window: NSWindow) async throws {
            window.makeFirstResponder(list)
            for _ in 0...row where list.selectedRow != row {
                try window.press("\u{F701}", code: 125)
                try await Task.sleep(for: .milliseconds(120))
            }
            #expect(list.selectedRow == row)
            try await emphasize(list)
        }

        /// AppKit only does this in the window that has the keyboard of the Mac, and this one is never shown.
        private func emphasize(_ list: NSTableView) async throws {
            try #require(list.rowView(atRow: list.selectedRow, makeIfNecessary: false)).isEmphasized = true
            try await Task.sleep(for: .milliseconds(200))
        }

        /// The background of a badge over the usual one, with the strength of `ThemeColor.tint`. Not with `blended`, which mixes them in another colour space.
        private func badge(_ color: ThemeColor, _ dark: Bool, in hidden: HiddenWindow) throws -> NSColor {
            var found: (top: NSColor, bottom: NSColor)?
            hidden.window.effectiveAppearance.performAsCurrentDrawingAppearance {
                if let top = color.nsColor.usingColorSpace(.sRGB), let bottom = Palette.surface.nsColor.usingColorSpace(.sRGB) { found = (top, bottom) }
            }
            let (top, bottom) = try #require(found), strength = dark ? 0.15 : 0.13
            func mixed(_ part: (NSColor) -> CGFloat) -> CGFloat { part(bottom) + strength * (part(top) - part(bottom)) }
            return NSColor(srgbRed: mixed(\.redComponent), green: mixed(\.greenComponent), blue: mixed(\.blueComponent), alpha: 1)
        }

        @Test(arguments: [false, true]) func aSelectedDocumentHasNoColoursOfItsOwn(_ dark: Bool) async throws {
            let fixture = try Fixture(FakeServer([.customers()]), engine: .mongodb)
            try await fixture.open("customers")
            fixture.workspace.perform(.showDocuments)
            let hidden = HiddenWindow(WorkspaceDetail().environment(fixture.workspace), size: CGSize(width: 820, height: 620), dark: dark)
            try await Task.sleep(for: .milliseconds(400))
            let list = try #require(hidden.window.contentView?.views(NSTableView.self).last { $0.numberOfRows == 6 })
            let colors = [HighlightToken.Kind.string, .number].map { Palette.syntax($0).nsColor }
            #expect(try hidden.pixels(of: colors, inRow: 0, of: list).allSatisfy { $0 > 0 })
            try await select(0, of: list, in: hidden.window)
            try save(hidden.png(), as: "focused-document-\(dark ? "dark" : "light")")
            #expect(try hidden.pixels(of: colors, inRow: 0, of: list) == [0, 0])
            // The next one keeps them.
            #expect(try hidden.pixels(of: colors, inRow: 1, of: list).allSatisfy { $0 > 0 })
        }

        @Test(arguments: [false, true]) func aSelectedNodeOfAJSONTreeHasNoColoursOfItsOwn(_ dark: Bool) async throws {
            let hidden = HiddenWindow(ValueViewer(.json(#"{"id": 37373737, "name": "███", "tags": ["a"]}"#)), size: CGSize(width: 360, height: 240), dark: dark)
            try await Task.sleep(for: .milliseconds(400))
            let list = try #require(hidden.window.contentView?.views(NSTableView.self).first)
            // The document, and then its fields. Thin letters never have the exact colour, and a block does.
            for (row, color) in [(1, Palette.syntax(.number)), (2, Palette.syntax(.string))] {
                #expect(try hidden.pixels(of: [color.nsColor], inRow: row, of: list)[0] > 0)
                try await select(row, of: list, in: hidden.window)
                if row == 1 { try save(hidden.png(), as: "focused-json-\(dark ? "dark" : "light")") }
                #expect(try hidden.pixels(of: [color.nsColor], inRow: row, of: list) == [0])
            }
        }

        @Test(arguments: [false, true]) func theBadgesOfASelectedRowKeepTheirBackground(_ dark: Bool) async throws {
            let fixture = try await Fixture.keys(.keys(["a": .text("1"), "b": .hash([("c", "1")])]))
            let hidden = HiddenWindow(SidebarView().environment(fixture.workspace), size: CGSize(width: 320, height: 300), dark: dark)
            try await Task.sleep(for: .milliseconds(400))
            let list = try #require(hidden.window.contentView?.views(NSTableView.self).first)
            // After the header and the first key.
            try await select(2, of: list, in: hidden.window)
            #expect(fixture.workspace.selectedTab?.key?.title == "b:c" || fixture.workspace.selectedTab?.key?.title == "b")
            try save(hidden.png(), as: "focused-key-\(dark ? "dark" : "light")")
            #expect(try hidden.pixels(of: [badge(Palette.syntax(.number), dark, in: hidden)], inRow: 2, of: list)[0] > 100)
        }

        @Test func theBadgeOfAnAgentKeepsItsBackgroundToo() async throws {
            let fixture = try Fixture()
            try await fixture.history.record(HistoryEntry(connectionID: fixture.workspace.id, connectionName: "Shop", engine: .postgres, origin: .agent, statement: "SELECT 1", status: .failed))
            try await fixture.start()
            fixture.workspace.sidebarSection = .history
            for dark in [false, true] {
                let hidden = HiddenWindow(SidebarView().environment(fixture.workspace), size: CGSize(width: 320, height: 300), dark: dark)
                try await Task.sleep(for: .milliseconds(400))
                let list = try #require(hidden.window.contentView?.views(NSTableView.self).first)
                hidden.window.makeFirstResponder(list)
                try hidden.window.press("\u{F701}", code: 125)
                try await Task.sleep(for: .milliseconds(120))
                try await emphasize(list)
                try save(hidden.png(), as: "focused-history-\(dark ? "dark" : "light")")
                #expect(try hidden.pixels(of: [badge(Palette.info, dark, in: hidden)], inRow: list.selectedRow, of: list)[0] > 100)
            }
        }
    }
}
