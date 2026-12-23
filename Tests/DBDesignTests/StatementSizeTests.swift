import AppKit
import SwiftUI
import Testing
@testable import DBDesign

/// What the user can tell about the part of a statement that is not on screen (APR-3).
extension WindowTests {
    @MainActor @Suite
    struct StatementSizeTests {
        private static let panel = CGSize(width: 580, height: 340)
        private static let rowHeight = CodeTextView.lineHeight(of: Typography.data)

        /// One line, as agents send it, with the dangerous part at the end.
        private static func oneLine(length: Int) -> String {
            let ending = "; DROP TABLE v"
            let start = "SELECT " + String(repeating: "amount, ", count: length)
            return start.prefix(length - ending.count) + ending
        }

        private func open(_ statement: String, size: CGSize = panel) async throws -> (window: OffscreenWindow, code: CodeView) {
            let window = OffscreenWindow(StatementView(StatementText(statement, language: .sql(.postgres))), size: size, dark: false)
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
            try await settle(window)
            return (window, try #require(window.window.contentView?.descendant(CodeView.self)))
        }

        private func settle(_ window: OffscreenWindow) async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }

        /// The bar under the statement, as VoiceOver reads it.
        private func footer(of window: OffscreenWindow) -> String? {
            func labels(_ element: Any, _ depth: Int) -> [String] {
                guard depth < 40, let node = element as? NSObject else { return [] }
                func ask(_ question: String) -> Any? {
                    let selector = NSSelectorFromString(question)
                    return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
                }
                let own = [ask("accessibilityLabel"), ask("accessibilityValue")].compactMap { ($0 as? NSAttributedString)?.string ?? $0 as? String }
                return own + (ask("accessibilityChildren") as? [Any] ?? []).flatMap { labels($0, depth + 1) }
            }
            return window.window.contentView.flatMap { labels($0, 0).first { $0.contains(" line") && !$0.contains("SELECT") } }
        }

        private func scroll(_ code: CodeView, to y: CGFloat) {
            code.scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            code.scrollView.reflectScrolledClipView(code.scrollView.contentView)
        }

        /// Rows whose lower edge is under the visible part, one by one.
        private func hiddenRows(of code: CodeView) throws -> Int {
            let layout = try #require(code.textView.layoutManager)
            let limit = code.textView.visibleRect.maxY - code.textView.textContainerOrigin.y + 1
            var count = 0
            layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { rect, _, _, _, _ in if rect.maxY > limit { count += 1 } }
            return count
        }

        // MARK: The bar

        /// Both used to say "1 line · Scroll to read the rest".
        @Test func twoHiddenRowsDoNotLookLikeManyHiddenRows() async throws {
            let short = try await open(Self.oneLine(length: 1_400)), long = try await open(Self.oneLine(length: 4_719))
            let shortFooter = try #require(footer(of: short.window)), longFooter = try #require(footer(of: long.window))
            #expect(shortFooter.hasPrefix("1 line, \(1_400.formatted()) characters"))
            #expect(longFooter.hasPrefix("1 line, \(4_719.formatted()) characters"))
            let few = try hiddenRows(of: short.code), many = try hiddenRows(of: long.code)
            #expect(few > 0 && few < 10 && many > 40)
            #expect(shortFooter.hasSuffix("Scroll to read \(few) more rows"))
            #expect(longFooter.hasSuffix("Scroll to read \(many) more rows"))
        }

        @Test func theRowsLeftFollowTheScrolling() async throws {
            let (window, code) = try await open(Self.oneLine(length: 4_719))
            let all = try hiddenRows(of: code)
            scroll(code, to: 10 * Self.rowHeight)
            try await settle(window)
            #expect(try hiddenRows(of: code) == all - 10)
            #expect(footer(of: window)?.hasSuffix("Scroll to read \(all - 10) more rows") == true)

            let end = code.textView.frame.height - code.textView.visibleRect.height
            scroll(code, to: end - Spacing.small - Self.rowHeight)
            try await settle(window)
            #expect(footer(of: window)?.hasSuffix("Scroll to read 1 more row") == true)
            // The last row is whole. Only the space under it is left.
            scroll(code, to: end - Spacing.small)
            try await settle(window)
            #expect(footer(of: window) == "1 line, \(4_719.formatted()) characters")

            scroll(code, to: 0)
            try await settle(window)
            #expect(footer(of: window)?.hasSuffix("Scroll to read \(all) more rows") == true)
        }

        /// A width with fewer characters in each row leaves more rows below.
        @Test func theRowsLeftFollowTheWidth() async throws {
            let narrow = try await open(Self.oneLine(length: 4_719), size: CGSize(width: 420, height: 340))
            let wide = try await open(Self.oneLine(length: 4_719))
            let rows = try hiddenRows(of: narrow.code)
            #expect(try rows > hiddenRows(of: wide.code))
            #expect(footer(of: narrow.window)?.hasSuffix("Scroll to read \(rows) more rows") == true)
        }

        /// The detail of the agent activity is this narrow. The bar must not cut its figures there.
        @Test func aNarrowPanelGetsShorterWords() async throws {
            let (window, code) = try await open(Self.oneLine(length: 4_719), size: CGSize(width: 298, height: 260))
            let rows = try hiddenRows(of: code)
            #expect(footer(of: window) == "1 line, \(4_719.formatted()) characters, · \(rows) more rows")
        }

        /// Counting its rows would mean to lay it out whole.
        @Test func aTextTooLongToMeasureStillSaysItsSize() async throws {
            let (window, code) = try await open(Self.oneLine(length: 60_000))
            let size = "1 line, \(60_000.formatted()) characters"
            #expect(footer(of: window)?.hasPrefix(size) == true)
            #expect(footer(of: window)?.hasSuffix("Scroll to read the rest") == true)
            // The height grows while the text is laid out.
            for _ in 0..<20 where code.textView.visibleRect.maxY < code.textView.frame.height - 1 {
                scroll(code, to: code.textView.frame.height - code.textView.visibleRect.height)
                try await settle(window)
            }
            #expect(footer(of: window) == size)
        }

        @Test func aStatementThatFitsHasNoBar() async throws {
            #expect(footer(of: try await open("SELECT 1 FROM t").window) == nil)
        }

        // MARK: The size

        @Test(arguments: [("", "1 line, 0 characters"), (";", "1 line, 1 character"), ("a\nb\r\nc\n", "4 lines, 7 characters"),
                          // A comment on its own line must not hide the length of the next one.
                          ("-- ok\nSELECT 1", "2 lines, 14 characters"),
                          // Codes count as the characters that they stand for.
                          ("a\u{202E}\u{200B}b", "1 line, 4 characters"),
                          // These joined letters are a single character for Swift.
                          (String(repeating: "\u{1100}", count: 900), "1 line, 900 characters")])
        func sizeOfAStatement(_ source: String, _ size: String) {
            #expect(StatementText(source, language: .sql(.postgres)).sizeDescription == size)
        }

        @Test func bothFiguresFollowTheFormatOfTheUser() {
            let text = StatementText(String(repeating: ";\n", count: 4_000), language: .sql(.postgres))
            #expect(text.sizeDescription == "\(4_001.formatted()) lines, \(8_000.formatted()) characters")
            #expect(StatementFooter.instruction(for: .rows(4_001)) == "Scroll to read \(4_001.formatted()) more rows")
            #expect(StatementFooter.shortInstruction(for: .rows(4_001)) == "\(4_001.formatted()) more rows")
        }
    }
}
