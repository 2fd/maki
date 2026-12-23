import AppKit
import SwiftUI

/// Rows of a hex dump: offset, bytes and the printable characters.
struct HexDump {
    let data: Data
    let bytesPerRow: Int

    var rowCount: Int { (data.count + bytesPerRow - 1) / bytesPerRow }

    struct Row: Equatable {
        var offset: String
        /// Two digits per byte, with a wider gap after each group of eight. Short rows are padded.
        var hex: String
        var characters: String
    }

    func row(_ index: Int) -> Row? {
        guard index >= 0, index < rowCount else { return nil }
        let bytes = data.dropFirst(index * bytesPerRow).prefix(bytesPerRow)
        var hex = "", characters = ""
        for (position, byte) in bytes.enumerated() {
            if position > 0 { hex += position % 8 == 0 ? "  " : " " }
            hex += Self.padded(String(byte, radix: 16), to: 2)
            characters += (0x20..<0x7F).contains(byte) ? String(UnicodeScalar(byte)) : "·"
        }
        let width = bytesPerRow * 3 - 1 + (bytesPerRow - 1) / 8
        hex += String(repeating: " ", count: width - hex.count)
        return Row(offset: Self.padded(String(index * bytesPerRow, radix: 16), to: 8), hex: hex, characters: characters)
    }

    private static func padded(_ digits: String, to count: Int) -> String { String(repeating: "0", count: max(count - digits.count, 0)) + digits }

    /// The most bytes per row that fit in some number of characters.
    static func bytesPerRow(fitting columns: Int) -> Int {
        [16, 8].first { 8 + 2 + $0 * 3 - 1 + ($0 - 1) / 8 + 2 + $0 <= columns } ?? 4
    }
}

struct HexDumpView: NSViewRepresentable {
    let data: Data

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = Palette.surface.nsColor
        let view = HexView(frame: .zero)
        view.autoresizingMask = [.width]
        scrollView.documentView = view
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let view = scrollView.documentView as? HexView, view.data != data else { return }
        view.data = data
        view.scroll(.zero)
    }
}

/// Draws only the rows on screen, so the size of the data does not matter.
private final class HexView: NSView {
    var data = Data() { didSet { resize() } }

    private static let rowHeight: CGFloat = 18, inset: CGFloat = 8
    private var dump = HexDump(data: Data(), bytesPerRow: 16)

    override var isFlipped: Bool { true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        if HexDump.bytesPerRow(fitting: columns) != dump.bytesPerRow { resize() }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        resize()
    }

    private var columns: Int { Int((bounds.width - 2 * Self.inset) / Typography.data.advance(of: "0")) }

    private func resize() {
        dump = HexDump(data: data, bytesPerRow: HexDump.bytesPerRow(fitting: columns))
        let height = CGFloat(dump.rowCount) * Self.rowHeight + 2 * Self.inset
        if frame.height != height { super.setFrameSize(NSSize(width: frame.width, height: height)) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let first = max(Int((dirtyRect.minY - Self.inset) / Self.rowHeight), 0)
        let last = min(Int((dirtyRect.maxY - Self.inset) / Self.rowHeight), dump.rowCount - 1)
        guard first <= last else { return }
        for index in first...last {
            guard let row = dump.row(index) else { continue }
            let line = NSMutableAttributedString()
            for (text, color) in [(row.offset + "  ", Palette.textSecondary), (row.hex + "  ", Palette.text), (row.characters, Palette.string)] {
                line.append(NSAttributedString(string: text, attributes: [.font: Typography.data, .foregroundColor: color.nsColor]))
            }
            line.draw(at: NSPoint(x: Self.inset, y: Self.inset + CGFloat(index) * Self.rowHeight + 1))
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Bytes" }
    override func accessibilityValue() -> Any? { (0..<4).compactMap { dump.row($0)?.hex }.joined(separator: " ") }
}
