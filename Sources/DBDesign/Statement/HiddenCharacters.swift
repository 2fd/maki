import AppKit
import CoreText
import Foundation

/// Text in which every character that a person could miss is spelled out, such as `⟨U+202E⟩` (APR-3).
public struct RevealedText: Sendable, Hashable {
    public struct Replacement: Sendable, Hashable {
        public let scalar: Unicode.Scalar
        /// UTF-16 offsets in the source.
        public let source: Range<Int>
        /// UTF-16 offsets in `text`.
        public let revealed: Range<Int>
    }

    public let text: String
    /// In order.
    public let replacements: [Replacement]

    /// How many characters of the source were replaced.
    public var count: Int { replacements.count }

    /// Moves sorted offsets of the source to `text`. An offset inside a replaced character moves to the start of its code.
    func revealedOffsets(of offsets: some Sequence<Int>) -> [Int] {
        var result: [Int] = []
        var next = 0
        var shift = 0
        for offset in offsets {
            while next < replacements.count, replacements[next].source.upperBound <= offset {
                shift = replacements[next].revealed.upperBound - replacements[next].source.upperBound
                next += 1
            }
            if next < replacements.count, replacements[next].source.contains(offset) {
                result.append(replacements[next].revealed.lowerBound)
            } else {
                result.append(offset + shift)
            }
        }
        return result
    }
}

/// Makes a statement show everything it contains. What is replaced:
/// - control characters, except tabs and line breaks (`\n` and `\r\n`; a lone `\r` is replaced);
/// - invisible characters: zero width, bidirectional controls, tags, fillers, variation selectors;
/// - spaces and line separators outside ASCII;
/// - marks that hide or alter other characters: over punctuation, struck through, or more than four on a letter;
/// - private and unassigned characters, which have no agreed appearance.
///
/// Joiners and selectors stay when they are part of one visible emoji. Letters of every script stay as they are.
///
/// The result is unambiguous: `⟨U+` in the source is replaced too, so each code in the text stands for one character.
public enum HiddenCharacters {
    public static func reveal(_ source: String) -> RevealedText {
        var scanner = Scanner(scalars: Array(source.unicodeScalars))
        return scanner.scan()
    }

    static func code(for scalar: Unicode.Scalar) -> String {
        let hex = String(scalar.value, radix: 16, uppercase: true)
        return "⟨U+\(String(repeating: "0", count: max(4 - hex.count, 0)))\(hex)⟩"
    }
}

private struct Scanner {
    let scalars: [Unicode.Scalar]
    private var index = 0
    private var output = String.UnicodeScalarView()
    private var sourceOffset = 0, outputOffset = 0
    private var replacements: [RevealedText.Replacement] = []
    /// Marks after the current letter; `nil` when the last thing written was not a letter.
    private var markCount: Int?
    private var emoji = EmojiJoiner()

    init(scalars: [Unicode.Scalar]) { self.scalars = scalars }

    mutating func scan() -> RevealedText {
        output.reserveCapacity(scalars.count)
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.isASCII {
                scanASCII(scalar)
            } else if let end = emojiEnd() {
                keep(through: end)
                markCount = nil
            } else {
                scanOther(scalar)
            }
        }
        return RevealedText(text: String(output), replacements: replacements)
    }

    private func scalar(at index: Int) -> Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

    private mutating func scanASCII(_ scalar: Unicode.Scalar) {
        switch scalar {
        case "0"..."9", "#", "*":
            // Keycap emoji: 1️⃣
            let isKeycap = self.scalar(at: index + 1) == "\u{FE0F}" && self.scalar(at: index + 2) == "\u{20E3}"
            keep(through: isKeycap ? index + 3 : index + 1)
            markCount = nil
        case "\r" where self.scalar(at: index + 1) == "\n":
            keep(through: index + 2)
            markCount = nil
        case "\n", "\t", " "..."~":
            keep(through: index + 1)
            markCount = scalar.properties.isAlphabetic ? 0 : nil
        default:
            replace(scalar)
        }
    }

    private mutating func scanOther(_ scalar: Unicode.Scalar) {
        let properties = scalar.properties
        if properties.isDefaultIgnorableCodePoint || Self.looksBlank(scalar) || (scalar == "⟨" && isCodeStart) { return replace(scalar) }
        switch properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .spaceSeparator, .lineSeparator, .paragraphSeparator, .enclosingMark:
            replace(scalar)
        case .nonspacingMark:
            guard let marks = markCount, marks < 4, properties.canonicalCombiningClass != .overlay else { return replace(scalar) }
            keep(through: index + 1)
            markCount = marks + 1
        case .spacingMark:
            guard markCount != nil else { return replace(scalar) }
            keep(through: index + 1)
            markCount = 0
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            keep(through: index + 1)
            markCount = 0
        default:
            keep(through: index + 1)
            markCount = nil
        }
    }

    /// Braille blank and the object placeholder are symbols without ink.
    private static func looksBlank(_ scalar: Unicode.Scalar) -> Bool { scalar == "\u{2800}" || scalar == "\u{FFFC}" }

    private var isCodeStart: Bool { scalar(at: index + 1) == "U" && scalar(at: index + 2) == "+" }

    private mutating func keep(through end: Int) {
        for scalar in scalars[index..<end] {
            output.append(scalar)
            sourceOffset += UTF16.width(scalar)
            outputOffset += UTF16.width(scalar)
        }
        index = end
    }

    private mutating func replace(_ scalar: Unicode.Scalar) {
        let code = HiddenCharacters.code(for: scalar)
        // One by one: appending a collection counts the whole output each time.
        for scalar in code.unicodeScalars { output.append(scalar) }
        let source = sourceOffset..<sourceOffset + UTF16.width(scalar)
        let revealed = outputOffset..<outputOffset + code.utf16.count
        replacements.append(.init(scalar: scalar, source: source, revealed: revealed))
        sourceOffset = source.upperBound
        outputOffset = revealed.upperBound
        markCount = nil
        index += 1
    }

    // MARK: Emoji

    /// End of the emoji that starts here, with its selectors, skin tones and joined parts.
    private mutating func emojiEnd() -> Int? {
        guard let first = emojiElementEnd(from: index) else { return nil }
        var ends = [first]
        while ends.count <= EmojiJoiner.maximumParts, let last = ends.last, scalar(at: last) == "\u{200D}", let next = emojiElementEnd(from: last + 1) {
            ends.append(next)
        }
        // The longest sequence that the font draws as one picture: any other joiner would be invisible.
        while ends.count > 1, let end = ends.last {
            if emoji.isJoined(scalars[index..<end]) { return end }
            ends.removeLast()
        }
        return first
    }

    private func emojiElementEnd(from start: Int) -> Int? {
        guard let base = scalar(at: start), !base.isASCII, base.properties.isEmoji else { return nil }
        guard let next = scalar(at: start + 1) else { return start + 1 }
        let isStyled = next == "\u{FE0F}" || (next == "\u{FE0E}" && !base.properties.isEmojiPresentation)
        let hasSkinTone = next.properties.isEmojiModifier && base.properties.isEmojiModifierBase
        return isStyled || hasSkinTone ? start + 2 : start + 1
    }
}

/// Asks the emoji font whether a sequence with joiners is one picture. New emoji work without a table to maintain.
private struct EmojiJoiner {
    /// The longest sequences are families and couples, with four parts.
    static let maximumParts = 5
    /// Keeps hostile text from causing endless layout work. Past it, joiners are replaced.
    private static let maximumChecks = 1000

    private var answers: [String: Bool] = [:]
    private lazy var font = CTFontCreateWithName("Apple Color Emoji" as CFString, 16, nil)
    private lazy var singleWidth = width(of: "😀")

    mutating func isJoined(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        let text = String(String.UnicodeScalarView(scalars))
        if let answer = answers[text] { return answer }
        guard answers.count < Self.maximumChecks else { return false }
        let answer = width(of: text) < singleWidth * 1.5
        answers[text] = answer
        return answer
    }

    private mutating func width(of text: String) -> Double {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        return CTLineGetTypographicBounds(line, nil, nil, nil)
    }
}
