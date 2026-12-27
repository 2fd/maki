import AppKit
import DBCore
import struct DBCore.SortOrder
import SwiftUI
@testable import DBDesign

/// A grid in a window that is never shown, driven with real key and mouse events, and the host around it.
@MainActor
final class GridHarness {
    @Observable final class Host {
        var content: GridContent
        var selection = GridSelection()
        var sort: [SortOrder] = []
        var layout = GridLayout()
        var commits: [(cell: GridCell, input: GridInput)] = []
        var deleted: [IndexSet] = []
        var endCount = 0
        var actions = GridActions()
        var format = ValueFormat()
        init(content: GridContent) { self.content = content }
    }

    private struct Root: View {
        @Bindable var host: Host
        var body: some View {
            DataGrid("Rows", content: host.content, selection: $host.selection, sort: host.sort, layout: $host.layout, actions: host.actions).environment(\.valueFormat, host.format)
        }
    }

    let host: Host
    let offscreen: OffscreenWindow
    var window: NSWindow { offscreen.window }
    let table: NSTableView

    init(_ content: GridContent, size: CGSize = CGSize(width: 800, height: 400), dark: Bool = false, configure: (Host) -> Void = { _ in }) throws {
        host = Host(content: content)
        let host = host
        host.actions.commit = { cell, input in
            if input == .text("invalid") { throw DBError.syntax(message: "“invalid” is not a number.", position: nil) }
            host.commits.append((cell, input))
            host.content.rows[cell.row][cell.column] = input == .null ? .null : .text(input.text ?? "")
            host.content.editedCells.insert(cell)
        }
        configure(host)
        offscreen = OffscreenWindow(Root(host: host), size: size, dark: dark)
        guard let table = offscreen.window.contentView?.descendant(NSTableView.self) else { throw DBError.unsupported("There is no table.") }
        self.table = table
        offscreen.window.makeFirstResponder(table)
    }

    /// Lets SwiftUI pass the changes on.
    func settle() async {
        try? await Task.sleep(for: .milliseconds(30))
        window.layoutIfNeeded()
    }

    func cellText(row: Int, column: Int) -> String? {
        (table.view(atColumn: column, row: row, makeIfNecessary: true) as? GridCellView)?.accessibilityValue() as? String
    }

    var editorView: NSTextView? { table.descendant(NSTextView.self) }

    // MARK: Events

    func press(_ key: NSEvent.SpecialKey, _ modifiers: NSEvent.ModifierFlags = []) {
        let text = String(key.unicodeScalar)
        send(text, modifiers)
    }

    func type(_ text: String) { (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }

    @discardableResult
    func shortcut(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let event = keyEvent(key, modifiers) else { return false }
        return window.performKeyEquivalent(with: event)
    }

    private func send(_ text: String, _ modifiers: NSEvent.ModifierFlags) {
        guard let event = keyEvent(text, modifiers) else { return }
        window.firstResponder?.keyDown(with: event)
    }

    private func keyEvent(_ text: String, _ modifiers: NSEvent.ModifierFlags) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: keyCodes[text] ?? 0)
    }

    private let keyCodes: [String: UInt16] = ["\r": 36, "\t": 48, "\u{19}": 48, "\u{1B}": 53, "\u{7F}": 51, "\u{F700}": 126, "\u{F701}": 125, "\u{F702}": 123, "\u{F703}": 124, "n": 45]

    func click(row: Int, column: Int, count: Int = 1, _ modifiers: NSEvent.ModifierFlags = []) {
        let frame = table.frameOfCell(atColumn: column, row: row)
        let point = table.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        inNestedRunLoop {
            for click in 1...count {
                // The table tracks the mouse until the button goes up, so that event has to be in the queue already.
                if let up = self.mouseEvent(.leftMouseUp, point, click, modifiers) { NSApp.postEvent(up, atStart: false) }
                if let down = self.mouseEvent(.leftMouseDown, point, click, modifiers) { self.table.mouseDown(with: down) }
                while NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true) != nil {}
            }
        }
    }

    /// AppKit stops the current run loop when it finds a posted event. Stopping the outer one would end the test process, with
    /// exit code 0 and without running the other tests.
    private func inNestedRunLoop(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { work() } }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(1))
    }

    func contextMenu(row: Int, column: Int) -> NSMenu? {
        let frame = table.frameOfCell(atColumn: column, row: row)
        return mouseEvent(.rightMouseDown, table.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil), 1, []).flatMap(table.menu)
    }

    private func mouseEvent(_ type: NSEvent.EventType, _ point: NSPoint, _ count: Int, _ modifiers: NSEvent.ModifierFlags) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)
    }
}

extension GridInput {
    var text: String? { if case .text(let text) = self { text } else { nil } }
}

extension GridContent {
    /// Columns `c0…`, all editable text, and values `r<row>c<column>`.
    static func sample(rows: Int = 50, columns: Int = 4) -> GridContent {
        GridContent(loadID: 1, columns: (0..<columns).map { GridColumn(name: "c\($0)", typeName: "text", kind: .text, isEditable: true) },
                    rows: (0..<rows).map { row in (0..<columns).map { .text("r\(row)c\($0)") } })
    }
}
