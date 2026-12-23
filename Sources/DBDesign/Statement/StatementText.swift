import DBLanguage
import Foundation

/// A statement prepared for `StatementView`. Preparing a long one takes time, so build it once per statement.
public struct StatementText: Sendable, Hashable {
    public let revealed: RevealedText
    public let lineCount: Int
    /// Unicode scalars of the original statement. Visible characters would let joined letters make a long text look short.
    public let characterCount: Int
    /// Whether the text is short enough to lay out whole. A longer one surely needs all the height there is.
    let isMeasurable: Bool
    /// What the text view shows. The offsets below belong to it.
    let layout: LaidOutText
    /// Syntax colours.
    let spans: [ColoredSpan]
    let codes: [Range<Int>]
    /// Text of a script that is written from right to left.
    let rightToLeftRuns: [Range<Int>]

    public init(_ statement: String, language: QueryLanguage) {
        revealed = HiddenCharacters.reveal(statement)
        lineCount = revealed.text.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        characterCount = statement.unicodeScalars.count
        isMeasurable = revealed.text.utf16.count <= 50_000
        layout = LaidOutText(revealed.text)
        // The colours come from the original text, so they show what the server will read.
        let spans = Self.spans(of: SyntaxHighlighter.tokens(in: statement, language: language), in: revealed)
        self.spans = zip(spans, layout.ranges(of: spans.map(\.range))).map { ColoredSpan(range: $1, color: $0.color) }
        codes = layout.ranges(of: revealed.replacements.map(\.revealed))
        rightToLeftRuns = layout.ranges(of: Self.rightToLeftRuns(in: revealed.text))
    }

    /// `1 line, 4,719 characters`. Agents often send a long statement in one line, so the lines alone do not tell how long it is.
    public var sizeDescription: String {
        let lines = lineCount == 1 ? "1 line" : "\(lineCount.formatted()) lines"
        return "\(lines), \(characterCount == 1 ? "1 character" : "\(characterCount.formatted()) characters")"
    }

    public static func == (left: StatementText, right: StatementText) -> Bool { left.revealed == right.revealed && left.spans == right.spans }
    public func hash(into hasher: inout Hasher) { hasher.combine(revealed) }

    private static func spans(of tokens: [HighlightToken], in revealed: RevealedText) -> [ColoredSpan] {
        let offsets = revealed.revealedOffsets(of: tokens.lazy.flatMap { [$0.range.lowerBound, $0.range.upperBound] })
        let codes = revealed.replacements.map { ColoredSpan(range: $0.revealed, color: Palette.warning) }
        guard !codes.isEmpty else {
            return tokens.indices.map { ColoredSpan(range: offsets[2 * $0]..<offsets[2 * $0 + 1], color: Palette.syntax(tokens[$0].kind)) }
        }
        var spans: [ColoredSpan] = []
        var nextCode = 0
        for (index, token) in tokens.enumerated() {
            var start = offsets[2 * index]
            let end = offsets[2 * index + 1]
            while nextCode < codes.count, codes[nextCode].range.lowerBound < end {
                let code = codes[nextCode]
                if start < code.range.lowerBound { spans.append(ColoredSpan(range: start..<code.range.lowerBound, color: Palette.syntax(token.kind))) }
                spans.append(code)
                start = max(start, code.range.upperBound)
                nextCode += 1
            }
            if start < end { spans.append(ColoredSpan(range: start..<end, color: Palette.syntax(token.kind))) }
        }
        return spans + codes[nextCode...]
    }

    /// Hebrew, Arabic and similar letters, with the spaces between them.
    private static func rightToLeftRuns(in text: String) -> [Range<Int>] {
        guard !text.utf8.allSatisfy({ $0 < 0x80 }) else { return [] }
        var runs: [Range<Int>] = []
        var offset = 0
        var start: Int?, end = 0
        for scalar in text.unicodeScalars {
            let width = UTF16.width(scalar)
            if isRightToLeft(scalar) {
                if start == nil { start = offset }
                end = offset + width
            } else if scalar != " ", let first = start {
                runs.append(first..<end)
                start = nil
            }
            offset += width
        }
        if let start { runs.append(start..<end) }
        return runs
    }

    /// The blocks that Unicode reserves for right-to-left scripts.
    private static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFE, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }

    /// What was replaced, for the notice: `right-to-left override, zero width space`.
    var replacedNames: [String] {
        var names: [String] = []
        for replacement in revealed.replacements {
            let properties = replacement.scalar.properties
            let name = properties.name?.lowercased() ?? (properties.generalCategory == .control ? "control character" : "unassigned character")
            if !names.contains(name) { names.append(name) }
            if names.count > 3 { return names.prefix(3) + ["others"] }
        }
        return names
    }
}
