import Foundation

/// A replacement in the text and where the selection goes after it.
struct TextEdit: Equatable {
    var range: NSRange
    var replacement: String
    var selection: NSRange
}

/// What Return and Tab do in the editor. Indentation uses spaces.
struct Indentation {
    let width: Int

    /// Keeps the indentation of the line, adds a level after an opening bracket and gives the closing one its own line.
    func newline(in text: NSString, selection: NSRange) -> TextEdit {
        let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let beforeCursor = text.substring(with: NSRange(location: line.location, length: selection.location - line.location))
        let indent = String(beforeCursor.prefix { $0 == " " || $0 == "\t" })
        let isAfterOpening = beforeCursor.last { $0 != " " && $0 != "\t" }.map { "([{".contains($0) } ?? false
        guard isAfterOpening else { return insertion("\n" + indent, over: selection) }
        let inner = "\n" + indent + String(repeating: " ", count: width)
        let end = NSMaxRange(selection)
        let isBeforeClosing = end < text.length && [0x29, 0x5D, 0x7D].contains(text.character(at: end))
        guard isBeforeClosing else { return insertion(inner, over: selection) }
        let cursor = selection.location + (inner as NSString).length
        return TextEdit(range: selection, replacement: inner + "\n" + indent, selection: NSRange(location: cursor, length: 0))
    }

    /// Moves the selected lines one level, or adds spaces up to the next stop.
    func tab(in text: NSString, selection: NSRange) -> TextEdit {
        guard spansLines(text, selection) else {
            let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
            let column = selection.location - line.location
            return insertion(String(repeating: " ", count: width - column % width), over: selection)
        }
        return editingLines(of: text, selection: selection) { $0.isEmpty ? "" : String(repeating: " ", count: width) + $0 }
    }

    func backtab(in text: NSString, selection: NSRange) -> TextEdit {
        editingLines(of: text, selection: selection) { line in
            if line.first == "\t" { return String(line.dropFirst()) }
            return String(line.dropFirst(min(line.prefix { $0 == " " }.count, width)))
        }
    }

    private func insertion(_ replacement: String, over selection: NSRange) -> TextEdit {
        TextEdit(range: selection, replacement: replacement, selection: NSRange(location: selection.location + (replacement as NSString).length, length: 0))
    }

    private func spansLines(_ text: NSString, _ selection: NSRange) -> Bool {
        text.rangeOfCharacter(from: .newlines, options: [], range: selection).location != NSNotFound
    }

    private func editingLines(of text: NSString, selection: NSRange, _ edit: (String) -> String) -> TextEdit {
        // A selection that ends at the start of a line does not include that line.
        let trimmed = NSRange(location: selection.location, length: selection.length > 0 ? selection.length - 1 : 0)
        let range = text.lineRange(for: trimmed)
        let lines = text.substring(with: range).components(separatedBy: "\n")
        let edited = lines.map(edit)
        let replacement = edited.joined(separator: "\n")
        let firstShift = (edited[0] as NSString).length - (lines[0] as NSString).length
        let start = max(selection.location + firstShift, range.location)
        let end = NSMaxRange(selection) + (replacement as NSString).length - range.length
        return TextEdit(range: range, replacement: replacement, selection: NSRange(location: start, length: max(end - start, 0)))
    }
}
