import AppKit
import DBLanguage
import Foundation

/// Settings of the editor (SET-2). Values out of range are brought into it.
public struct EditorStyle: Sendable, Hashable {
    /// `nil`, or a font that is not installed, uses the monospaced system font.
    public var fontName: String?
    public var fontSize: Double
    public var tabWidth: Int
    public var wrapsLines: Bool

    public init(fontName: String? = nil, fontSize: Double = 13, tabWidth: Int = 4, wrapsLines: Bool = true) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.tabWidth = tabWidth
        self.wrapsLines = wrapsLines
    }

    @MainActor var font: NSFont {
        let size = fontSize.isFinite ? min(max(fontSize, 8), 48) : 13
        return fontName.flatMap { NSFont(name: $0, size: size) } ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }
    var indentation: Indentation { Indentation(width: min(max(tabWidth, 1), 16)) }
}

/// Where a statement failed (QRY-3). It disappears when the user edits the text.
public struct EditorMarker: Sendable, Hashable {
    /// UTF-16 offset in the text of the editor.
    public var offset: Int
    public var message: String
    public init(offset: Int, message: String) { self.offset = offset; self.message = message }
}

/// A piece of the text to run.
public struct EditorFragment: Sendable, Hashable {
    public let text: String
    /// UTF-16 offsets in the text of the editor. Add the position of a server error to `range.lowerBound` to mark it.
    public let range: Range<Int>

    /// What ⌘↩ runs: the selection, or the statement under the cursor (QRY-2). `nil` when there is nothing to run.
    /// - Parameter selection: UTF-16 offsets; clamped to the text.
    public static func current(in text: String, selection: Range<Int>, language: QueryLanguage) -> EditorFragment? {
        let units = text as NSString
        let selection = selection.clamped(to: 0..<units.length)
        let selected = units.substring(with: NSRange(selection))
        if !selected.allSatisfy(\.isWhitespace) { return EditorFragment(text: selected, range: selection) }
        return StatementSplitter.statement(at: selection.lowerBound, in: text, language: language)
            .map { EditorFragment(text: $0.text, range: $0.range) }
    }
}

public enum EditorCommand: Sendable, Hashable {
    /// ⌘↩
    case run(EditorFragment)
    /// ⌘⇧↩
    case runAll
    /// ⌘.
    case cancel
}

// MARK: Completion

public struct EditorCompletion: Sendable, Hashable {
    public enum Kind: Sendable, Hashable, CaseIterable { case keyword, function, table, view, column, schema, database, other }

    public var label: String
    /// Text that replaces the word, for example with quotes.
    public var insertion: String
    /// Secondary text, such as the type of a column.
    public var detail: String?
    public var kind: Kind

    public init(_ label: String, insertion: String? = nil, detail: String? = nil, kind: Kind) {
        self.label = label
        self.insertion = insertion ?? label
        self.detail = detail
        self.kind = kind
    }
}

public struct EditorCompletionRequest: Sendable, Hashable {
    public let text: String
    /// UTF-16 offset.
    public let cursor: Int
    /// The user asked for it with ⌥Esc or F5, instead of just typing.
    public let isExplicit: Bool
}

public struct EditorCompletionList: Sendable, Hashable {
    /// UTF-16 offsets of the word that is being completed, up to the cursor.
    public var range: Range<Int>
    /// Best first.
    public var items: [EditorCompletion]
    public init(range: Range<Int>, items: [EditorCompletion]) { self.range = range; self.items = items }
}

/// Called while the user types. A newer request cancels the task of the previous one.
public typealias EditorCompletionProvider = @MainActor (EditorCompletionRequest) async -> EditorCompletionList?
