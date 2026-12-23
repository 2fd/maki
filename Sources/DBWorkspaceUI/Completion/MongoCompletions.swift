import DBCore
import DBDesign
import DBLanguage
import Foundation

/// What can go at the cursor of a mongosh command.
@MainActor
struct MongoCompletions {
    let catalog: SchemaCatalog
    let usesCatalog: Bool

    func candidates(in text: String, at cursor: Int) async -> (Range<Int>, String, [CompletionCandidate])? {
        let source = text as NSString
        let word = CurrentWord(in: source, cursor: cursor)
        let before = Self.code(in: source, before: word.range.lowerBound)
        // Operators are often written inside quotes; names are not.
        if word.text.hasPrefix("$") { return (word.range, word.text, CompletionCandidate.functions(Self.operators, detail: "operator", weight: CompletionCandidate.fitting)) }
        guard !before.isInsideString else { return nil }
        return (word.range, word.text, before.text.last == "." ? members(after: before.text.dropLast()) : await names(in: before.text))
    }

    // MARK: After a dot

    private func members(after text: Substring) -> [CompletionCandidate] {
        // A chain can have each method in a line of its own.
        let text = text.reversed().drop(while: \.isWhitespace).reversed()
        if text.last == ")" { return CompletionCandidate.functions(Self.cursorMethods, detail: "method", weight: CompletionCandidate.fitting) }
        let path = text.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" || $0 == "." }.reversed()
        let names = String(path).split(separator: ".")
        guard names.first == "db" else { return [] }
        if names.count > 1 { return CompletionCandidate.functions(Self.collectionMethods, detail: "method", weight: CompletionCandidate.fitting) }
        return collections + CompletionCandidate.functions(Self.databaseMethods, detail: "method", weight: CompletionCandidate.fitting)
    }

    private var collections: [CompletionCandidate] {
        guard usesCatalog else { return [] }
        return (catalog.objects.value ?? []).map { object in
            let name = object.ref.name
            let isPlain = name.first.map { $0.isLetter || $0 == "_" } == true && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            return CompletionCandidate(item: EditorCompletion(name, insertion: isPlain ? name : "getCollection(\(Self.quoted(name)))", detail: object.ref.kind.noun, kind: .table), weight: CompletionCandidate.likely)
        }
    }

    // MARK: Anything else

    private func names(in text: String) async -> [CompletionCandidate] {
        let isInsideDocument = text.count { $0 == "{" } > text.count { $0 == "}" }
        let words = CompletionCandidate.keywords(Vocabulary.keywords(for: .mongo), like: "a") + CompletionCandidate.functions(Self.constructors)
        guard isInsideDocument, usesCatalog, let collection = Self.collection(in: text),
              let object = catalog.objects.value?.first(where: { $0.ref.name == collection }) else { return words }
        return await catalog.suggestedColumns(of: object.ref).map { field in
            let isPlain = field.name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            return CompletionCandidate(item: EditorCompletion(field.name, insertion: isPlain ? field.name : Self.quoted(field.name), detail: field.typeName, kind: .column), weight: CompletionCandidate.likely)
        } + words
    }

    /// The last `db.name` before the cursor.
    private static func collection(in text: String) -> String? {
        guard let start = text.range(of: "db.", options: .backwards)?.upperBound else { return nil }
        let name = text[start...].prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        guard name == "getCollection" else { return String(name) }
        let argument = text[name.endIndex...].dropFirst(2)
        return String(argument.prefix { $0 != "\"" && $0 != "'" })
    }

    /// The command around the cursor, up to it. A command is short; what is farther away does not matter.
    private static func code(in source: NSString, before end: Int) -> (text: String, isInsideString: Bool) {
        let start = max(0, end - 8_000)
        let text = source.substring(with: NSRange(start..<end))
        let line = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""
        var quote: Character?, isEscaped = false
        for character in line {
            if isEscaped { isEscaped = false; continue }
            if character == "\\" { isEscaped = quote != nil; continue }
            if let open = quote { if character == open { quote = nil } } else if character == "\"" || character == "'" { quote = character }
        }
        return (text, quote != nil)
    }

    private static func quoted(_ text: String) -> String { (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    // MARK: Words

    private static let functions = Vocabulary.functions(for: .mongo)
    private static let operators = functions.filter { $0.hasPrefix("$") }
    private static let methods = functions.filter { $0.first?.isLowercase == true }
    private static let constructors = functions.filter { $0.first?.isUppercase == true }
    private static let databaseMethods = methods.filter { ["getCollection", "runCommand"].contains($0) }
    private static let cursorMethods = methods.filter { ["count", "explain", "hint", "limit", "pretty", "projection", "skip", "sort", "toArray"].contains($0) }
    private static let collectionMethods = methods.filter { $0 == "count" || $0 == "explain" || (!databaseMethods.contains($0) && !cursorMethods.contains($0)) }
}
