import Foundation

/// Text for read-only viewers. The text system needs time in proportion to the longest line, and minutes for a line of a few
/// megabytes, so very long lines get extra breaks. They look like the lines that wrap: they have no number, and copying leaves
/// them out.
struct LaidOutText: Sendable, Hashable {
    let text: String
    /// UTF-16 offsets in `text` of the added breaks, in order.
    let softBreaks: [Int]

    static let maximumLine = 4000

    init(_ source: String) {
        guard Self.hasLongLine(source) else {
            (text, softBreaks) = (source, [])
            return
        }
        var output = String.UnicodeScalarView()
        output.reserveCapacity(source.utf8.count + source.utf8.count / Self.maximumLine)
        var breaks: [Int] = []
        var offset = 0, length = 0
        for scalar in source.unicodeScalars {
            // Not inside a letter with marks or an emoji, unless it goes on forever.
            if scalar == "\n" {
                length = 0
            } else if length >= Self.maximumLine, !Self.continuesCharacter(scalar) || length >= Self.maximumLine + 64 {
                breaks.append(offset)
                output.append("\n")
                offset += 1
                length = 0
            }
            output.append(scalar)
            let width = UTF16.width(scalar)
            offset += width
            length += width
        }
        text = String(output)
        softBreaks = breaks
    }

    private static func hasLongLine(_ text: String) -> Bool {
        var length = 0
        for byte in text.utf8 {
            length = byte == 0x0A ? 0 : length + 1
            if length > maximumLine { return true }
        }
        return false
    }

    private static func continuesCharacter(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.isASCII && (scalar.properties.isGraphemeExtend || scalar.properties.isEmojiModifier || scalar == "\u{200D}")
    }

    /// Moves sorted offsets of the source to `text`.
    func offsets(of source: some Sequence<Int>) -> [Int] {
        guard !softBreaks.isEmpty else { return Array(source) }
        var added = 0
        return source.map { offset in
            while added < softBreaks.count, softBreaks[added] - added <= offset { added += 1 }
            return offset + added
        }
    }

    func ranges(of source: [Range<Int>]) -> [Range<Int>] {
        guard !softBreaks.isEmpty else { return source }
        let offsets = offsets(of: source.lazy.flatMap { [$0.lowerBound, $0.upperBound] })
        return source.indices.map { offsets[2 * $0]..<offsets[2 * $0 + 1] }
    }
}
