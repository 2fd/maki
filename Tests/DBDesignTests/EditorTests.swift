import AppKit
import DBCore
import DBLanguage
import SwiftUI
import Testing
@testable import DBDesign

/// The editor in a window that is never shown, driven with real key events.
@MainActor
private final class EditorHarness {
    @Observable final class Host {
        var text: String
        var selection: Range<Int>
        var language = QueryLanguage.sql(.postgres)
        var style = EditorStyle()
        var marker: EditorMarker?
        var commands: [EditorCommand] = []
        var requests: [EditorCompletionRequest] = []
        init(text: String, cursor: Int) { self.text = text; selection = cursor..<cursor }
    }

    private struct Root: View {
        @Bindable var host: Host
        let completions: EditorCompletionProvider?
        var body: some View {
            QueryEditor(text: $host.text, selection: $host.selection, language: host.language, style: host.style, marker: host.marker, completions: completions) {
                host.commands.append($0)
            }
        }
    }

    let host: Host
    let offscreen: OffscreenWindow
    let view: CodeTextView

    /// `text` can have a `|` where the cursor goes.
    init(_ text: String = "", completions: (@MainActor (Host, EditorCompletionRequest) async -> EditorCompletionList?)? = nil) throws {
        let cursor = (text as NSString).range(of: "|").location
        host = Host(text: cursor == NSNotFound ? text : text.replacingOccurrences(of: "|", with: ""), cursor: cursor == NSNotFound ? 0 : cursor)
        let host = host
        var provider: EditorCompletionProvider?
        if let completions {
            provider = { request in
                host.requests.append(request)
                return await completions(host, request)
            }
        }
        offscreen = OffscreenWindow(Root(host: host, completions: provider), size: CGSize(width: 600, height: 300), dark: false)
        guard let view = offscreen.window.contentView?.descendant(CodeTextView.self) else { throw DBError.unsupported("There is no editor.") }
        self.view = view
        offscreen.window.makeFirstResponder(view)
    }

    /// The text with `|` at the cursor.
    var state: String {
        let text = NSMutableString(string: view.string)
        text.insert("|", at: view.selectedRange().location)
        return text as String
    }

    func settle(_ milliseconds: Int = 40) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    func type(_ text: String) { for letter in text { view.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0)) } }

    func press(_ text: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = []) {
        if let event = event(text, keyCode, modifiers) { view.keyDown(with: event) }
    }

    func shortcut(_ text: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        event(text, keyCode, modifiers).map(offscreen.window.performKeyEquivalent) ?? false
    }

    private func event(_ text: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: offscreen.window.windowNumber, context: nil,
                         characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: keyCode)
    }

    func enter() { press("\r", 36) }
    func tab() { press("\t", 48) }
    func escape() { press("\u{1B}", 53) }
    func down() { press("\u{F701}", 125, [.numericPad, .function]) }

    func color(at offset: Int) -> NSColor? {
        view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor
    }
}

extension WindowTests {
    @MainActor @Suite
    struct EditorTests {
        // MARK: Text

        @Test func keepsTextAndSelectionInStep() async throws {
            let editor = try EditorHarness("SELECT |")
            #expect(editor.state == "SELECT |")
            editor.type("1")
            #expect(editor.host.text == "SELECT 1")
            #expect(editor.host.selection == 8..<8)
            editor.host.text = "SELECT 22"
            editor.host.selection = 7..<9
            await editor.settle()
            #expect(editor.view.string == "SELECT 22")
            #expect(editor.view.selectedRange() == NSRange(location: 7, length: 2))
            // A selection that belongs to a longer text.
            editor.host.selection = 500..<900
            await editor.settle()
            #expect(editor.view.selectedRange() == NSRange(location: 9, length: 0))
        }

        @Test func typedTextIsNeverReplaced() throws {
            let editor = try EditorHarness()
            editor.type("SELECT \"a\" -- it's 'x'... http://a.b (c)")
            #expect(editor.host.text == "SELECT \"a\" -- it's 'x'... http://a.b (c)")
            let view = editor.view
            #expect(!view.isAutomaticQuoteSubstitutionEnabled && !view.isAutomaticDashSubstitutionEnabled && !view.isAutomaticTextReplacementEnabled)
            #expect(!view.isAutomaticSpellingCorrectionEnabled && !view.isContinuousSpellCheckingEnabled && !view.isRichText && !view.smartInsertDeleteEnabled)
            #expect(view.inlinePredictionType == .no)
        }

        @Test func undoGoesBackThroughChangesOfBothSides() async throws {
            let editor = try EditorHarness("a|")
            let undo = try #require(editor.view.undoManager)
            #expect(!undo.canUndo)
            editor.host.text = "from the host"
            await editor.settle()
            undo.undo()
            #expect(editor.view.string == "a")
            #expect(editor.host.text == "a")
        }

        // MARK: Colours and marks

        @Test func coloursFollowTheLanguage() async throws {
            let editor = try EditorHarness("SELECT 'a'")
            await editor.settle()
            #expect(editor.color(at: 0) == Palette.keyword.nsColor)
            #expect(editor.color(at: 8) == Palette.string.nsColor)
            editor.host.language = .redis
            await editor.settle()
            #expect(editor.color(at: 8) != Palette.string.nsColor || editor.color(at: 0) != nil)
            editor.host.text = "GET key"
            await editor.settle()
            #expect(editor.color(at: 0) == Palette.keyword.nsColor)
        }

        @Test func longTextsAreColouredWhereTheyAreSeen() async throws {
            let editor = try EditorHarness(String(repeating: "SELECT 'a' FROM t;\n", count: 10_000))
            for _ in 0..<100 where editor.color(at: 0) == nil { await editor.settle() }
            #expect(editor.color(at: 0) == Palette.keyword.nsColor)
            let end = (editor.view.string as NSString).length - 19
            #expect(editor.color(at: end) == nil)
            editor.view.scrollRangeToVisible(NSRange(location: end, length: 1))
            #expect(editor.color(at: end) == Palette.keyword.nsColor)
        }

        @Test func marksTheErrorUntilTheTextChanges() async throws {
            let editor = try EditorHarness("SELECT 1;\nSELECT nme FROM t")
            editor.host.marker = EditorMarker(offset: 17, message: "column nme does not exist")
            await editor.settle()
            let gutter = try #require(editor.offscreen.window.contentView?.descendant(LineNumberGutter.self))
            #expect(editor.view.decorations == [.init(range: NSRange(location: 17, length: 3), style: .error)])
            #expect(gutter.errorLine?.line == 1)
            #expect(gutter.toolTip == "column nme does not exist")
            editor.type("x")
            #expect(editor.view.decorations.isEmpty)
            #expect(gutter.errorLine == nil)
            // Positions that the server got wrong.
            for offset in [-5, 9999] {
                editor.host.marker = EditorMarker(offset: offset, message: "\(offset)")
                await editor.settle()
                #expect(editor.view.decorations.count == 1)
            }
            editor.host.text = ""
            editor.host.marker = EditorMarker(offset: 3, message: "empty")
            await editor.settle()
            #expect(gutter.errorLine?.line == 0)
        }

        @Test func matchesBracketsOutsideStringsAndComments() {
            func pair(_ text: String, _ cursor: Int) -> [Int]? {
                BracketMatcher.pair(at: cursor, in: text as NSString, tokens: SyntaxHighlighter.tokens(in: text, language: .sql(.postgres))).map { [$0.0, $0.1] }
            }
            #expect(pair("f(a, (b))", 2) == [1, 8])
            #expect(pair("f(a, (b))", 9) == [8, 1])
            #expect(pair("f(a, (b))", 8) == [7, 5])
            #expect(pair("(')' /* ) */ )", 0) == [0, 13])
            #expect(pair("'(' )", 2) == nil)
            #expect(pair("(a", 0) == nil)
            #expect(pair("a", 1) == nil)
            #expect(pair("", 0) == nil)
            let mongo = "db.a.find({b: [1, {c: 2}]})"
            let tokens = SyntaxHighlighter.tokens(in: mongo, language: .mongo)
            #expect(BracketMatcher.pair(at: 10, in: mongo as NSString, tokens: tokens).map { [$0.0, $0.1] } == [9, 26])
        }

        // MARK: Indentation

        @Test func returnKeepsAndOpensLevels() throws {
            let plain = try EditorHarness("SELECT a\n    , b|")
            plain.enter()
            #expect(plain.state == "SELECT a\n    , b\n    |")
            let bracket = try EditorHarness("  WHERE id IN (|)")
            bracket.enter()
            #expect(bracket.state == "  WHERE id IN (\n      |\n  )")
            let open = try EditorHarness("f(|a")
            open.enter()
            #expect(open.state == "f(\n    |a")
            open.view.undoManager?.undo()
            #expect(open.view.string == "f(a")
        }

        @Test func tabMovesLines() async throws {
            let editor = try EditorHarness("ab|c")
            editor.tab()
            #expect(editor.state == "ab  |c")
            editor.host.text = "one\ntwo\n\nthree"
            editor.host.selection = 1..<9
            await editor.settle()
            editor.tab()
            #expect(editor.host.text == "    one\n    two\n\nthree")
            #expect(editor.view.selectedRange() == NSRange(location: 5, length: 12))
            editor.press("\u{19}", 48, .shift)
            #expect(editor.host.text == "one\ntwo\n\nthree")
            editor.press("\u{19}", 48, .shift)
            #expect(editor.host.text == "one\ntwo\n\nthree")
        }

        @Test func indentationStaysInRangeForAnySelection() {
            var random = SplitMix(seed: 3)
            let pieces = ["a", " ", "\n", "\t", "(", ")", "ñ", "😀", "  ", "\r\n"]
            for _ in 0..<3000 {
                let text = (0..<Int.random(in: 0...12, using: &random)).map { _ in pieces.randomElement(using: &random) ?? "" }.joined() as NSString
                let start = Int.random(in: 0...text.length, using: &random)
                let selection = NSRange(location: start, length: Int.random(in: 0...(text.length - start), using: &random))
                let indentation = Indentation(width: Int.random(in: 1...8, using: &random))
                for edit in [indentation.newline(in: text, selection: selection), indentation.tab(in: text, selection: selection), indentation.backtab(in: text, selection: selection)] {
                    #expect(NSMaxRange(edit.range) <= text.length)
                    let result = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
                    #expect(edit.selection.location >= 0 && NSMaxRange(edit.selection) <= result.length)
                }
            }
        }

        // MARK: Commands

        @Test func runsTheStatementUnderTheCursorTheSelectionOrEverything() async throws {
            let editor = try EditorHarness("SELECT 1;\nSELECT |2;\n")
            #expect(editor.shortcut("\r", 36, .command))
            #expect(editor.host.commands == [.run(EditorFragment(text: "SELECT 2", range: 10..<18))])
            editor.view.setSelectedRange(NSRange(location: 7, length: 1))
            #expect(editor.shortcut("\r", 36, .command))
            #expect(editor.host.commands.last == .run(EditorFragment(text: "1", range: 7..<8)))
            #expect(editor.shortcut("\r", 36, [.command, .shift]))
            #expect(editor.shortcut(".", 47, .command))
            #expect(Array(editor.host.commands.suffix(2)) == [.runAll, .cancel])
            #expect(editor.host.text == "SELECT 1;\nSELECT 2;\n")
            let empty = try EditorHarness("  -- nothing")
            #expect(empty.shortcut("\r", 36, .command))
            #expect(empty.host.commands.isEmpty)
        }

        @Test func fragmentsIgnoreBlankAndWrongSelections() {
            let text = "SELECT 1;   SELECT '😀'"
            #expect(EditorFragment.current(in: text, selection: 9..<11, language: .sql(.mysql))?.text == "SELECT 1")
            #expect(EditorFragment.current(in: text, selection: 900..<999, language: .sql(.mysql))?.text == "SELECT '😀'")
            #expect(EditorFragment.current(in: "", selection: 0..<0, language: .mongo) == nil)
        }

        @Test func opensTheFindBar() throws {
            let editor = try EditorHarness("SELECT 1")
            #expect(editor.shortcut("f", 3, .command))
            #expect(editor.view.enclosingScrollView?.isFindBarVisible == true)
        }

        @Test func fontSettingsApplyToEverything() async throws {
            let editor = try EditorHarness("SELECT 1")
            editor.host.style = EditorStyle(fontName: "Menlo", fontSize: 20, tabWidth: 3)
            await editor.settle()
            #expect(editor.view.font?.fontName.hasPrefix("Menlo") == true)
            #expect(editor.view.font?.pointSize == 20)
            editor.host.style = EditorStyle(fontName: "A font that does not exist", fontSize: .nan, tabWidth: -4)
            await editor.settle()
            #expect(editor.view.font?.isFixedPitch == true)
            #expect(editor.view.font?.pointSize == 13)
            editor.tab()
            #expect(editor.host.text == " SELECT 1")
        }

        @Test func longLinesCanScrollInsteadOfWrapping() async throws {
            let editor = try EditorHarness("SELECT " + String(repeating: "1, ", count: 200))
            let wrapped = editor.view.frame.height
            editor.host.style.wrapsLines = false
            await editor.settle()
            editor.view.layoutManager?.ensureLayout(for: try #require(editor.view.textContainer))
            #expect(editor.view.frame.width > 2000)
            #expect(editor.view.layoutManager?.usedRect(for: try #require(editor.view.textContainer)).height ?? .infinity < wrapped)
            editor.host.style.wrapsLines = true
            await editor.settle()
            #expect(editor.view.frame.width <= 600)
        }

        // MARK: Completion

        private static let names = ["users", "user_roles", "orders"]

        private static func complete(_ host: EditorHarness.Host, _ request: EditorCompletionRequest) async -> EditorCompletionList? {
            let text = Array(request.text.utf16.prefix(request.cursor))
            let start = (text.lastIndex { $0 == 0x20 || $0 == 0x2E } ?? -1) + 1
            let word = String(decoding: text[start...], as: UTF16.self)
            let items = FuzzyMatcher.rank(names, query: word) { $0 }.map { EditorCompletion($0.item, insertion: $0.item == "orders" ? "\"orders\"" : nil, kind: .table) }
            return EditorCompletionList(range: start..<request.cursor, items: items)
        }

        @Test func completesWhileTyping() async throws {
            let editor = try EditorHarness("SELECT * FROM |", completions: Self.complete)
            editor.type("us")
            await editor.settle(120)
            // One request per pause.
            #expect(editor.host.requests.map(\.cursor) == [16])
            editor.enter()
            #expect(editor.state == "SELECT * FROM users|")
            #expect(editor.host.text == "SELECT * FROM users")
            // The list is closed, so Return is a new line again.
            editor.enter()
            #expect(editor.state == "SELECT * FROM users\n|")
        }

        @Test func theListFollowsTheKeys() async throws {
            let editor = try EditorHarness("|", completions: Self.complete)
            editor.type("us")
            await editor.settle(120)
            editor.down()
            editor.tab()
            #expect(editor.host.text == "user_roles")
            editor.type(" or")
            await editor.settle(120)
            editor.enter()
            #expect(editor.host.text == "user_roles \"orders\"")
            editor.type(" us")
            await editor.settle(120)
            editor.escape()
            editor.enter()
            #expect(editor.host.text == "user_roles \"orders\" us\n")
        }

        @Test func aFastTypistNeverGetsTheWrongWord() async throws {
            let editor = try EditorHarness("|", completions: Self.complete)
            editor.type("u")
            await editor.settle(120)
            // The new letters are not in the answer of the provider yet, but the list already takes them into account.
            editor.type("ser_")
            editor.enter()
            #expect(editor.host.text == "user_roles")
            editor.view.undoManager?.undo()

            let complete = try EditorHarness("|", completions: Self.complete)
            complete.type("use")
            await complete.settle(120)
            complete.type("rs")
            complete.enter()
            #expect(complete.host.text == "users\n")
        }

        @Test func lateAndWrongAnswersAreIgnored() async throws {
            let slow = try EditorHarness("|") { host, request in
                try? await Task.sleep(for: .milliseconds(80))
                return await Self.complete(host, request)
            }
            slow.type("us")
            await slow.settle(70)
            slow.view.setSelectedRange(NSRange(location: 0, length: 0))
            await slow.settle(150)
            slow.enter()
            #expect(slow.host.text == "\nus")

            for range in [-3..<2, 0..<99, 1..<1] {
                let wrong = try EditorHarness("|") { _, _ in EditorCompletionList(range: range, items: [EditorCompletion("x", kind: .other)]) }
                wrong.type("us")
                await wrong.settle(120)
                wrong.enter()
                #expect(wrong.host.text == "us\n")
            }
        }

        @Test func completionCanBeAskedFor() async throws {
            let editor = try EditorHarness("SELECT |", completions: Self.complete)
            editor.view.complete(nil)
            await editor.settle(60)
            #expect(editor.host.requests.map(\.isExplicit) == [true])
            editor.enter()
            #expect(editor.host.text == "SELECT users")
        }
}
}
