import AppKit
import DBAgent
import DBCore
import DBStore
import SwiftUI
import Synchronization
import Testing
@testable import DBApprovalUI

extension WindowTests {
    /// The panel and the curtain with real windows, far from any screen and transparent, so that nobody sees them.
    @MainActor @Suite
    struct WindowBehaviourTests {
        private func press(_ keyCode: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                               characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
            }
        }

        private static let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)

        /// On a screen of its own: with the real one, where a panel ends would depend on the Mac.
        private func panel(for model: ApprovalModel) -> PromptPanel {
            PromptPanel(title: "Test", content: ApprovalView(model, availableHeight: 800), areas: { [Self.screen] }, onCancel: { model.deny() }, onVisibilityChange: { _ in })
        }

        @Test func noKeyApprovesAndEscDenies() async throws {
            let device = FakeDevice()
            var decisions: [ApprovalDecision] = []
            let model = ApprovalModel(makeRequest(.query(statement: "SELECT 1;\nSELECT 2;")), authenticator: device.authenticator(), allowsPassword: true, time: .system,
                                      completion: { decisions.append($0) })
            let panel = panel(for: model)
            #expect(panel.makeFirstResponder(try #require(panel.contentView?.firstTextView)))
            for (code, text) in [(36, "\r"), (76, "\u{3}"), (49, " "), (48, "\t"), (16, "y"), (0, "a")] as [(UInt16, String)] {
                try press(code, text, in: panel)
                try press(code, text, modifiers: .command, in: panel)
            }
            await settle()
            #expect(decisions.isEmpty)
            #expect(device.methods.isEmpty)
            try press(53, "\u{1b}", in: panel)
            #expect(decisions == [.denied(.deniedByUser)])
        }

        /// APR-6. The last one is ⌘W in a Greek keyboard. ⌘Q and the others are of the app where the user was, and answer nothing.
        @Test(arguments: [(13, "w", true), (47, ".", true), (13, "ς", true), (12, "q", false), (45, "n", false)] as [(UInt16, String, Bool)])
        func closingTheWindowDenies(_ code: UInt16, _ character: String, _ denies: Bool) throws {
            var decisions: [ApprovalDecision] = []
            let model = ApprovalModel(makeRequest(), authenticator: FakeDevice().authenticator(), allowsPassword: true, time: .system, completion: { decisions.append($0) })
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: character,
                                                      charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
            #expect(panel(for: model).performKeyEquivalent(with: event))
            #expect(decisions == (denies ? [.denied(.deniedByUser)] : []))
        }

        /// The buttons that show more of the file are the only ones that a key could press.
        @Test func noKeyApprovesARestore() async throws {
            let device = FakeDevice()
            var decisions: [ApprovalDecision] = []
            let model = ApprovalModel(makeRequest(makeRestore(), on: makeConnection(access: .readWrite)), authenticator: device.authenticator(), allowsPassword: true, time: .system,
                                      completion: { decisions.append($0) })
            let panel = panel(for: model)
            #expect(panel.contentView?.firstTextView == nil && panel.makeFirstResponder(nil))
            for (code, text) in [(36, "\r"), (76, "\u{3}"), (49, " "), (48, "\t"), (49, " "), (16, "y")] as [(UInt16, String)] {
                try press(code, text, in: panel)
                try press(code, text, modifiers: .command, in: panel)
            }
            await settle()
            #expect(decisions.isEmpty && device.methods.isEmpty)
            try press(53, "\u{1b}", in: panel)
            #expect(decisions == [.denied(.deniedByUser)])
        }

        @Test func thePanelIsOverEverythingAndDoesNotActivateTheApp() {
            let panel = panel(for: ApprovalModel(makeRequest(), authenticator: FakeDevice().authenticator(), allowsPassword: true, time: .system, completion: { _ in }))
            #expect(panel.styleMask.contains(.nonactivatingPanel) && !panel.styleMask.contains(.closable))
            #expect(panel.level > .floating && !panel.hidesOnDeactivate && panel.canBecomeKey && !panel.canBecomeMain)
            #expect(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]))
            #expect(panel.frame.width == ApprovalView.width)
            panel.stayUnderDialogs { true }
            #expect(panel.level == .floating && panel.isFloating)
            panel.stayUnderDialogs { false }
            #expect(panel.level > .floating)
            panel.isFloating = false
            #expect(panel.level == .normal)
        }

        @Test func thePanelStaysOnTheScreen() {
            let main = CGRect(x: 0, y: 40, width: 1_440, height: 800), side = CGRect(x: 1_440, y: 0, width: 1_000, height: 700)
            func clamped(_ x: CGFloat, _ y: CGFloat, height: CGFloat = 400) -> CGPoint? {
                PanelPlacement.clamped(CGRect(x: x, y: y, width: 580, height: height), to: [main, side])?.origin
            }
            #expect(clamped(300, 200) == CGPoint(x: 300, y: 200))
            #expect(clamped(-100, 700) == CGPoint(x: 0, y: 440))
            #expect(clamped(1_300, -50) == CGPoint(x: 1_440, y: 0))
            #expect(clamped(9_000, 9_000) == CGPoint(x: 1_860, y: 300))
            // Too high for the screen: the top is what matters.
            #expect(clamped(0, 40, height: 900) == CGPoint(x: 0, y: -60))
            #expect(PanelPlacement.clamped(CGRect(x: 1, y: 2, width: 3, height: 4), to: []) == nil)
            let origin = PanelPlacement.origin(for: CGSize(width: 580, height: 400), in: main)
            #expect(origin == CGPoint(x: 430, y: 296))
        }

        /// The top moves only if the panel would not fit under it.
        @Test(arguments: [false, true]) func thePanelFollowsItsContentAndKeepsItsTop(_ isAtTheBottom: Bool) async throws {
            let device = FakeDevice()
            let model = ApprovalModel(makeRequest(), authenticator: device.authenticator(), allowsPassword: true, time: .system, completion: { _ in })
            let panel = panel(for: model)
            #expect(panel.frame.width == ApprovalView.width && panel.frame.height > 250)
            panel.setFrameOrigin(isAtTheBottom ? CGPoint(x: 300, y: 0) : PanelPlacement.origin(for: panel.frame.size, in: Self.screen))
            let before = panel.frame
            model.visibilityChanged(true)
            try await eventually("the sensor is on") { device.isSensorOn }
            try device.answer(.rejected)
            // There is one more line under the sensor.
            try await eventually("it grows") { panel.frame.height > before.height }
            #expect(panel.frame.minX == before.minX && (isAtTheBottom ? panel.frame.minY == 0 : panel.frame.maxY == before.maxY))
        }

        /// The title bar takes no space: the content starts at the top of the window.
        @Test func theContentFillsTheWindow() async throws {
            let model = ApprovalModel(makeRequest(on: makeConnection("Shop production", environment: .production), reason: "Counting."), authenticator: FakeDevice().authenticator(),
                                      allowsPassword: true, time: .system, completion: { _ in })
            let panel = panel(for: model)
            panel.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(100))
            let content = try #require(panel.contentView), frame = try #require(content.superview)
            #expect(content.frame == frame.bounds)
            let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try save(try #require(bitmap.representation(using: .png, properties: [:])), as: "approval-window")
            #expect(panel.frame.size == fittingSize(of: ApprovalView(model, availableHeight: 800)))
        }

        // MARK: Curtain

        private func makeWindow(_ title: String) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = title
            window.alphaValue = 0.01
            window.orderBack(nil)
            return window
        }

        @Test func lockingHidesEveryWindowAndUnlockingBringsThemBack() async throws {
            let windows = [makeWindow("Shop production"), makeWindow("Settings")], closed = makeWindow("Closed")
            closed.orderOut(nil)
            defer { for window in windows + [closed] { window.close() } }
            try #require(windows.allSatisfy { $0.isVisible }, "This environment cannot order windows")
            let open = Mutex(windows + [closed])
            let curtain = WindowCurtain { open.withLock { $0 } }
            let vault = ConnectionVault(backend: InMemoryVaultBackend())
            try await vault.setSetting(Data(#"{"isEnabled":true}"#.utf8), for: AppLock.settingKey)
            let device = FakeDevice()
            let lock = AppLock(vault: vault, policies: StubPolicies(), authenticator: device.authenticator(), curtain: curtain, time: .system)
            await lock.start()
            #expect(windows.allSatisfy { !$0.isVisible && $0.alphaValue == 0 })

            // One that opens while it is locked.
            let late = makeWindow("Late")
            defer { late.close() }
            open.withLock { $0.append(late) }
            lock.lockNow()
            #expect(!late.isVisible)

            lock.windowVisibilityChanged(true)
            lock.beginUnlocking()
            try await eventually("the sensor is on") { device.isSensorOn }
            try device.answer(.succeeded)
            try await eventually("it is unlocked") { !lock.isContentHidden }
            for window in windows + [late] {
                #expect(window.isVisible)
                #expect(abs(window.alphaValue - 0.01) < 0.001 && !window.ignoresMouseEvents)
            }
            #expect(!closed.isVisible)
        }
    }
}
