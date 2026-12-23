import AppKit
import DBCore
import SwiftUI
import Testing
@testable import DBDesign

@MainActor @Observable
private final class Host {
    var text = ""
    var events: [String] = []
}

extension WindowTests {
    @MainActor @Suite
    struct ComponentTests {
        @Test func theSearchFieldTypesMovesAndSubmits() async throws {
            struct Root: View {
                @Bindable var host: Host
                var body: some View {
                    SearchField(text: $host.text, prompt: "Filter tables", isFocusedOnAppear: true, onMove: { host.events.append("\($0)") }, onSubmit: { host.events.append("submit") })
                }
            }
            let host = Host()
            let window = OffscreenWindow(Root(host: host), size: CGSize(width: 200, height: 30), dark: false).window
            try await Task.sleep(for: .milliseconds(50))
            let field = try #require(window.contentView?.descendant(NSSearchField.self))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("ord", replacementRange: NSRange(location: 0, length: 0))
            #expect(host.text == "ord")
            for selector in [#selector(NSResponder.moveDown), #selector(NSResponder.moveUp), #selector(NSResponder.insertNewline)] { editor.doCommand(by: selector) }
            #expect(host.events == ["down", "up", "submit"])
            host.text = "users"
            try await Task.sleep(for: .milliseconds(50))
            #expect(field.stringValue == "users")
            #expect(field.accessibilityLabel() == "Filter tables")
        }

        @Test func largeValuesAreReadyAfterAMoment() async throws {
            let line = "a line of text\n"
            let window = OffscreenWindow(ValueViewer(.text(String(repeating: line, count: 5000))), size: CGSize(width: 300, height: 200), dark: false).window
            #expect(window.contentView?.descendant(CodeTextView.self) == nil)
            for _ in 0..<100 where window.contentView?.descendant(CodeTextView.self) == nil { try await Task.sleep(for: .milliseconds(20)) }
            #expect(window.contentView?.descendant(CodeTextView.self)?.string.utf16.count == 5000 * line.utf16.count)
        }

        @Test func snapshotsHaveTheSizeAndTheAppearance() throws {
            func color(dark: Bool) throws -> NSColor? {
                let png = SnapshotRenderer.png(of: Rectangle().fill(Palette.surface), size: CGSize(width: 30, height: 20), dark: dark)
                let image = try #require(NSBitmapImageRep(data: png))
                #expect(image.pixelsWide == 60 && image.pixelsHigh == 40)
                return image.colorAt(x: 30, y: 20)?.usingColorSpace(.sRGB)
            }
            let light = try color(dark: false), dark = try color(dark: true)
            #expect(try #require(light).brightnessComponent > 0.95)
            #expect(try #require(dark).brightnessComponent < 0.2)
            #expect(SnapshotRenderer.png(of: Text("x"), size: .zero, dark: false).isEmpty)
        }

        @Test func snapshotsCanWaitForTheContent() async throws {
            struct Late: View {
                @State private var isReady = false
                var body: some View { (isReady ? Color.black : Color.white).task { isReady = true } }
            }
            let png = await SnapshotRenderer.png(of: Late(), size: CGSize(width: 10, height: 10), dark: false, after: .milliseconds(60))
            #expect(try #require(NSBitmapImageRep(data: png)?.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB)).brightnessComponent < 0.1)
        }
}
}
