import DBCore
import Foundation

/// The character set and the collation that a database gives to what does not choose its own. A table always says its own in a copy, and
/// the parameters and variables of a routine do not.
struct DatabaseDefaults: Sendable, Hashable {
    /// In lowercase, and safe in a statement.
    private(set) var characterSet: String?
    private(set) var collation: String?

    var isEmpty: Bool { characterSet == nil && collation == nil }

    /// As the options of `ALTER DATABASE`.
    var sql: String { [characterSet.map { "CHARACTER SET \($0)" }, collation.map { "COLLATE \($0)" }].compactMap(\.self).joined(separator: " ") }

    /// Anything that is not a name of the server is left out.
    init(characterSet: String? = nil, collation: String? = nil) {
        self.characterSet = characterSet.flatMap { $0.isWord ? $0.lowercased() : nil }
        self.collation = collation.flatMap { $0.isWord ? $0.lowercased() : nil }
    }

    /// Whether they are different in something that both say.
    func contradicts(_ other: DatabaseDefaults) -> Bool {
        func differ(_ one: String?, _ other: String?) -> Bool { if let one, let other { Self.currentName(one) != Self.currentName(other) } else { false } }
        return differ(characterSet, other.characterSet) || differ(collation, other.collation)
    }

    /// MySQL 8.0.30 and MariaDB 10.6 changed the name of `utf8`.
    private static func currentName(_ name: String) -> String { name == "utf8" || name.hasPrefix("utf8_") ? "utf8mb3\(name.dropFirst(4))" : name }

    // MARK: In a file

    private static let label = "Database defaults: "

    /// A comment for the start of a copy.
    var note: String { Self.label + sql }

    /// What the start of a copy of this app says. `nil` in any other file.
    init?(startOf input: DumpReader) throws {
        let start = String(decoding: try DumpReader(input.file).read(upTo: 1 << 14), as: UTF8.self)
        let comments = start.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix { $0.hasPrefix("-- ") || $0 == "--" }
        guard let note = comments.lazy.map({ $0.dropFirst(3) }).first(where: { $0.hasPrefix(Self.label) }) else { return nil }
        guard let head = try? StatementHead(Data("ALTER DATABASE \(note.dropFirst(Self.label.count))".utf8)), !head.defaults.isEmpty else { return nil }
        self = head.defaults
    }
}

extension MySQLSession {
    /// Of the database in use. `nil` when the server does not say.
    func databaseDefaults() async throws -> DatabaseDefaults? {
        do {
            guard let row = try await rows("SELECT @@character_set_database, @@collation_database").first, row.count == 2 else { return nil }
            let defaults = DatabaseDefaults(characterSet: row[0].text, collation: row[1].text)
            return defaults.isEmpty ? nil : defaults
        } catch DBError.server {
            return nil
        }
    }
}
