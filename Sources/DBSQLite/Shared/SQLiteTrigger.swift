import DBCore
import DBLanguage

/// A trigger, as its definition in the schema says it.
public struct SQLiteTrigger: Sendable {
    public enum Event: String, Sendable { case insert = "INSERT", update = "UPDATE", delete = "DELETE" }

    public let name: String
    public let table: String
    /// `nil` when the definition cannot be read with certainty.
    public let event: Event?
    /// Every name in it, folded: the tables that it writes in are among them.
    let names: Set<String>

    /// The rows are `name`, `tbl_name` and `sql`.
    public static let query = "SELECT name, tbl_name, sql FROM sqlite_schema WHERE type = 'trigger' ORDER BY rowid"

    /// - Parameter row: Of `query`. `nil` for one that does not have its columns.
    public init?(_ row: ResultRow) {
        guard row.count == 3, let name = row[0].displayText, let table = row[1].displayText else { return nil }
        self.name = name
        self.table = table
        var words = DefinitionText.tokens(row[2].displayText ?? "")?.filter { !$0.isTrivia }[...] ?? []
        names = Set(words.compactMap { ($0.kind == .string ? String($0.text.dropFirst().dropLast()) : $0.name(in: .sqlite))?.folded })

        // CREATE TRIGGER IF NOT EXISTS main.name BEFORE INSERT ON …
        func skip(_ keywords: String...) { while let word = words.first?.keyword, keywords.contains(word) { words = words.dropFirst() } }
        skip("CREATE", "TEMP", "TEMPORARY", "TRIGGER")
        if words.dropFirst(2).first?.keyword == "EXISTS" { words = words.dropFirst(3) }
        words = words.dropFirst(words.dropFirst().first?.isSymbol(".") == true ? 3 : 1)
        skip("BEFORE", "AFTER", "INSTEAD", "OF")
        event = words.first?.keyword.flatMap(Event.init)
    }

    /// Whether a new row of the table runs it.
    public var actsOnInsert: Bool { event == .insert || event == nil }
}
