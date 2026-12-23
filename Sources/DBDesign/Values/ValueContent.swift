import DBCore
import Foundation

/// A value prepared for `ValueViewer`: the ways in which it can be read.
struct ValueContent: Sendable {
    enum Face: String, Sendable, Hashable { case tree = "Tree", formatted = "Formatted", text = "Text", hex = "Hex" }

    /// The best one first.
    private(set) var faces: [Face] = []
    private(set) var outline: JSONOutline?
    private(set) var formatted = LaidOutText("")
    private(set) var text = LaidOutText("")
    private(set) var data = Data()
    /// What does not fit in the text faces, said to the user.
    private(set) var notice: String?
    let size: String

    /// The text system needs seconds to lay out more than this, and the window would stop.
    static let maximumText = 2_000_000

    init(_ value: DBValue) {
        switch value {
        case .bytes(let data):
            self.data = data
            size = data.count.formatted(.byteCount(style: .binary))
            faces = [.hex]
            // Text saved in a binary column.
            if data.count <= Self.maximumText, !data.isEmpty, let text = String(validating: data, as: UTF8.self), !text.unicodeScalars.contains(where: Self.isBinary) {
                addText(text)
            }
        case let value:
            let text = value.displayText ?? ""
            let count = text.unicodeScalars.count
            size = count == 1 ? "1 character" : "\(count.formatted()) characters"
            addText(text)
        }
    }

    private mutating func addText(_ full: String) {
        let first = full.utf8.first { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }
        if first == UInt8(ascii: "{") || first == UInt8(ascii: "["), let outline = JSONOutline(full) {
            self.outline = outline
            formatted = cut(outline.prettyPrinted())
            faces = [.tree, .formatted] + faces
        }
        text = cut(full)
        // The text of a JSON value is less useful than its tree, and the bytes less than a text.
        faces.insert(.text, at: outline == nil ? 0 : 2)
    }

    private mutating func cut(_ text: String) -> LaidOutText {
        guard text.utf8.count > Self.maximumText else { return LaidOutText(text) }
        notice = "The text is too long to show whole. Copy gives you all of it."
        return LaidOutText(String(text.unicodeScalars.prefix(Self.maximumText / 4)))
    }

    private static func isBinary(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control && !["\n", "\r", "\t"].contains(scalar)
    }
}
