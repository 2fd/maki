import DBCore
import DBDesign
import DBLanguage
import Foundation
import SwiftUI

/// The start of a document, laid out and coloured for a list.
struct DocumentPreview: Identifiable, Sendable {
    let id: Int
    let source: String
    let text: AttributedString
    /// Lines that did not fit. `nil` when nobody counted them.
    let hiddenLineCount: Int?

    static let shortLineCount = 24, longLineCount = 2_000
    /// Reading a longer one takes too long for a list.
    private static let maximumLength = 256 * 1_024

    init(_ document: String, id: Int, lineCount: Int = shortLineCount) {
        self.id = id
        source = document
        guard document.utf8.count <= Self.maximumLength, let pretty = (try? MongoDocument(extendedJSON: document))?.prettyJSON else {
            text = AttributedString(document.prefix(2_000))
            hiddenLineCount = document.utf8.count > 2_000 ? nil : 0
            return
        }
        let lines = pretty.split(separator: "\n", maxSplits: lineCount, omittingEmptySubsequences: false)
        text = Self.colored(lines.prefix(lineCount).joined(separator: "\n"))
        hiddenLineCount = lines.count > lineCount ? lines[lineCount].utf8.count { $0 == 0x0A } + 1 : 0
    }

    var isWhole: Bool { hiddenLineCount == 0 }

    /// A page of documents takes a while, so not on the main thread, and an edit does not prepare the others again.
    @concurrent
    static func previews(of documents: [String], reusing old: [DocumentPreview] = []) async -> [DocumentPreview] {
        var previews: [DocumentPreview] = []
        previews.reserveCapacity(documents.count)
        for (index, document) in documents.enumerated() {
            if Task.isCancelled { return [] }
            previews.append(old.indices.contains(index) && old[index].source == document ? old[index] : DocumentPreview(document, id: index))
        }
        return previews
    }

    private static func colored(_ text: String) -> AttributedString {
        let units = Array(text.utf16)
        let tokens = SyntaxHighlighter.tokens(in: text, language: .mongo)
        var result = AttributedString(), position = 0
        func append(_ range: Range<Int>, _ color: ThemeColor) {
            guard !range.isEmpty else { return }
            var piece = AttributedString(String(decoding: units[range], as: UTF16.self))
            piece.foregroundColor = color.color
            result += piece
        }
        for (index, token) in tokens.enumerated() {
            append(position..<token.range.lowerBound, Palette.text)
            // The names of the fields look like texts, and there are as many of them as values.
            let isName = token.kind == .string && index + 1 < tokens.count && units[tokens[index + 1].range.lowerBound] == 0x3A
            append(token.range, isName ? Palette.text : Palette.syntax(token.kind))
            position = token.range.upperBound
        }
        append(position..<units.count, Palette.text)
        return result
    }
}
