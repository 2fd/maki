import AppKit
import SwiftUI
import Testing
@testable import DBApprovalUI

extension WindowTests {
    /// The keyboard and the front of a panel that is never on screen.
    @MainActor @Suite
    struct PanelKeyboardTests {
        /// Says that it has the keyboard, as it would on screen.
        private final class KeyPanel: PromptPanel {
            var hasKeyboard = true
            override var isKeyWindow: Bool { hasKeyboard }
        }

        private final class Editor: NSView {
            var copies = 0
            override var acceptsFirstResponder: Bool { true }
            @objc func copy(_ sender: Any?) { copies += 1 }
        }

        private let foreground = FakeForeground()

        private func panel(onCancel: @escaping () -> Void = {}, onFrontChange: @escaping (Bool) -> Void = { _ in }) -> KeyPanel {
            KeyPanel(title: "Test", content: Text("A question").padding(), focus: foreground.focus, onCancel: onCancel, onVisibilityChange: { _ in }, onFrontChange: onFrontChange)
        }

        private func key(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                          characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }

        private let shortcuts: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("q", 12, .command), ("n", 45, .command), ("w", 13, .command), ("t", 17, .command), ("\r", 36, .command), (",", 43, .command), ("l", 37, [.command, .control]),
            ("e", 14, [.command, .option]), ("N", 45, [.command, .shift]), ("d", 2, .control),
        ]

        /// ⌘Q for the app where the user was must not quit this one.
        @Test func shortcutsForOtherAppsDoNotReachTheMenus() throws {
            let panel = panel()
            for (text, code, modifiers) in shortcuts { #expect(panel.performKeyEquivalent(with: try key(text, code, modifiers, in: panel)), "\(text)") }
            // These go on to the content, for example to scroll or to press a button.
            for (text, code) in [("\r", 36), (" ", 49), ("\t", 48), ("a", 0)] as [(String, UInt16)] {
                #expect(!panel.performKeyEquivalent(with: try key(text, code, [], in: panel)))
            }
            // The lock window among the others is an ordinary window of the app.
            panel.isFloating = false
            for (text, code, modifiers) in shortcuts { #expect(!panel.performKeyEquivalent(with: try key(text, code, modifiers, in: panel)), "\(text)") }
        }

        @Test func whatThePanelNeedsFromTheEditMenuWorks() throws {
            var cancels = 0
            let panel = panel(onCancel: { cancels += 1 }), editor = Editor()
            panel.contentView?.addSubview(editor)
            #expect(panel.makeFirstResponder(editor))
            #expect(panel.performKeyEquivalent(with: try key("c", 8, .command, in: panel)))
            #expect(editor.copies == 1 && cancels == 0)
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            text.string = "SELECT 1"
            panel.contentView?.addSubview(text)
            #expect(panel.makeFirstResponder(text))
            #expect(panel.performKeyEquivalent(with: try key("a", 0, .command, in: panel)))
            #expect(text.selectedRange() == NSRange(location: 0, length: 8))
            // The end of a long statement.
            #expect(panel.performKeyEquivalent(with: try key("\u{F701}", 125, .command, in: panel)))
            #expect(text.selectedRange() == NSRange(location: 8, length: 0))
            #expect(cancels == 0)
            #expect(panel.performKeyEquivalent(with: try key(".", 47, .command, in: panel)))
            #expect(cancels == 1)
        }

        @Test func aClickBringsTheAppToTheFront() throws {
            for isFloating in [true, false] {
                foreground.isActive = false
                let panel = panel(), before = foreground.requests
                panel.isFloating = isFloating
                for _ in 0..<2 {
                    panel.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 2, y: 2), modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                }
                #expect(foreground.isActive && foreground.requests == before + 1)
            }
        }

        /// What the view of macOS for the sensor asks for before it works.
        @Test func theFrontNeedsAnActiveAppAndTheKeyboard() {
            var changes: [Bool] = []
            let panel = panel(onFrontChange: { changes.append($0) }), notification = Notification(name: NSWindow.didBecomeKeyNotification)
            panel.windowDidBecomeKey(notification)
            #expect(changes.isEmpty)
            foreground.isActive = true
            panel.appActivityChanged()
            panel.windowDidBecomeKey(notification)
            #expect(changes == [true])
            panel.hasKeyboard = false
            panel.windowDidResignKey(notification)
            #expect(changes == [true, false])
            panel.hasKeyboard = true
            panel.windowDidBecomeKey(notification)
            foreground.isActive = false
            panel.appActivityChanged()
            #expect(changes == [true, false, true, false])
        }

        /// Next to "Deny", the way to go on has to be the one that stands out. It still only opens the dialog of macOS (APR-5).
        @Test func thePasswordButtonStandsOut() async throws {
            let device = FakeDevice()
            device.problem = .notAvailable
            let model = ApprovalModel(makeRequest(), authenticator: device.authenticator(), allowsPassword: true, time: .system, denyOthers: {}, completion: { _ in })
            model.visibilityChanged(true)
            #expect(model.flow.phase == .passwordOffered(.notAvailable))
            // A window without the keyboard draws all its buttons grey.
            let panel = KeyPanel(title: "Test", content: ApprovalView(model, availableHeight: 800).environment(\.controlActiveState, .key), focus: foreground.focus, onCancel: {}, onVisibilityChange: { _ in })
            panel.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(150))
            let view = try #require(panel.contentView), bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try save(try #require(bitmap.representation(using: .png, properties: [:])), as: "approval-password-key-window")
            // In the middle of the panel, over the row with "Deny".
            let scale = CGFloat(bitmap.pixelsHigh) / view.bounds.height
            let colors = stride(from: 60, to: 110, by: 2).compactMap { bitmap.colorAt(x: bitmap.pixelsWide / 2 - Int(70 * scale), y: bitmap.pixelsHigh - Int(CGFloat($0) * scale))?.usingColorSpace(.sRGB) }
            #expect(colors.contains { $0.saturationComponent > 0.5 }, "The button is as grey as the others")
        }
    }
}
