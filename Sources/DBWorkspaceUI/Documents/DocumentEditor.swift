import DBCore
import DBDesign
import DBLanguage
import Foundation
import Observation

/// The JSON of one document while the user edits it (DOC-3). It says at once what is wrong with it, and what would change its type.
@MainActor @Observable
final class DocumentEditor: Identifiable {
    struct Problem: Error, Equatable, Sendable {
        let message: String
        /// UTF-16 offset in the text.
        var position: Int?
    }

    enum Check: Equatable, Sendable {
        case checking
        case valid(MongoDocument, [TypeChange])
        case invalid(Problem)
    }

    /// A longer text would stop the window while it is laid out.
    nonisolated static let maximumLength = 1_000_000

    let isNew: Bool
    /// `nil` for a document that is not in the server.
    let original: MongoDocument?
    var text: String { didSet { if text != oldValue { validate() } } }
    /// UTF-16 offsets in `text`.
    var selection: Range<Int>
    private(set) var check = Check.checking
    /// Why the document could not be taken. The sheet stays, because the text is only here.
    private(set) var conflict: String?

    @ObservationIgnored private let onClose: @MainActor (MongoDocument?) -> String?
    @ObservationIgnored private var checking: Task<Void, Never>?

    /// - Parameters:
    ///   - document: Extended JSON, or `nil` to start from nothing.
    ///   - onClose: gets the new document, or `nil` when the user cancels. It closes the sheet, or returns why it cannot.
    init(document: String?, isNew: Bool, onClose: @escaping @MainActor (MongoDocument?) -> String?) {
        self.isNew = isNew
        self.onClose = onClose
        let parsed = document.flatMap { try? MongoDocument(extendedJSON: $0) }
        original = isNew ? nil : parsed
        // What this app cannot read is still worth showing, with the reason.
        text = parsed?.prettyJSON ?? document ?? "{\n  \n}"
        selection = document == nil ? 4..<4 : 0..<0
        validate()
    }

    /// Where the text is wrong.
    var marker: EditorMarker? {
        if case .invalid(let problem) = check, let position = problem.position { EditorMarker(offset: position, message: problem.message) } else { nil }
    }

    var isChanged: Bool {
        guard case .valid(let document, _) = check else { return true }
        return document.editableJSON != original?.editableJSON
    }

    /// Line of the mistake, from 1.
    var problemLine: Int? { marker.map { marker in text.utf16.prefix(marker.offset).reduce(1) { $1 == 0x0A ? $0 + 1 : $0 } } }
    func revealProblem() { if let marker { selection = marker.offset..<marker.offset } }

    var canKeep: Bool { if case .valid = check { isChanged } else { false } }
    /// The document waits with the other changes until the user saves them.
    func keep() { if canKeep, case .valid(let document, _) = check { conflict = onClose(document) } }
    func cancel() { conflict = onClose(nil) }

    private func validate() {
        checking?.cancel()
        // Up to this size it takes less than the user can notice, and the answer does not blink.
        if text.utf8.count <= 20_000 { return check = Self.check(text, original) }
        check = .checking
        checking = Task { [text, original] in
            let result = await Self.checkLater(text, original)
            if !Task.isCancelled { check = result }
        }
    }

    @concurrent
    private static func checkLater(_ text: String, _ original: MongoDocument?) async -> Check { check(text, original) }

    /// The same rules as the driver, but while there is still something to correct.
    nonisolated static func check(_ text: String, _ original: MongoDocument?) -> Check {
        do {
            var document = try MongoDocument(extendedJSON: text)
            if let field = document.first(where: { $0.key.hasPrefix("$") }) { return .invalid(Problem(message: "The name of a field cannot start with “$”: \(field.key).")) }
            if let original, let id = original["_id"] {
                if let new = document["_id"] {
                    guard new == id else { return .invalid(Problem(message: "The _id of a document cannot change. Duplicate the document and delete this one.")) }
                } else {
                    // The server keeps it, so the document shows it too.
                    document = MongoDocument([MongoDocument.Field(key: "_id", value: id)] + document.fields)
                }
            }
            return .valid(document, original.map { TypeChange.between($0, document) } ?? [])
        } catch DBError.syntax(let message, let position) {
            return .invalid(Problem(message: message, position: position))
        } catch {
            return .invalid(Problem(message: error.localizedDescription))
        }
    }
}
