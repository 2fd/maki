import DBCore
import DBLanguage
import Foundation

/// A definition that is not safe in a file, or that lost something on its way.
struct UntrustedDefinition: Error {
    let kind: ObjectDefinition.Kind
    let name: String
}

/// The `CREATE` statement of an object as `SHOW CREATE` gives it, with the settings that were in use when it was made.
struct ObjectDefinition: Sendable {
    enum Kind: String, Sendable {
        case table = "TABLE", view = "VIEW", sequence = "SEQUENCE"
        case trigger = "TRIGGER", procedure = "PROCEDURE", function = "FUNCTION", package = "PACKAGE", packageBody = "PACKAGE BODY", event = "EVENT"

        /// It can have semicolons, and its meaning depends on the settings of the session that creates it.
        var isCode: Bool {
            switch self {
            case .table, .view, .sequence: false
            case .trigger, .procedure, .function, .package, .packageBody, .event: true
            }
        }
    }

    let kind: Kind
    let name: String
    private(set) var text: String
    private(set) var sqlMode: String?
    private(set) var collation: String?
    private(set) var databaseCollation: String?
    private(set) var timeZone: String?

    /// Longer than any real one. Reading it takes many times its size in memory.
    private static let maximumLength = 8 << 20

    /// - Returns: `nil` when the server hides the statement, as it does with a routine that the user may only run.
    /// - Throws: `UntrustedDefinition`
    init?(_ kind: Kind, _ name: String, in database: String, _ result: StatementResult) throws {
        guard let row = result.rows.first, row.count == result.columns.count else { throw WireReader.malformed }
        var text: String?
        for (column, value) in zip(result.columns, row) {
            let field = value.isNull ? nil : value.text
            switch column.name.lowercased() {
            case "sql original statement", "create \(kind.rawValue.lowercased())", "create table": text = field
            case "sql_mode": sqlMode = field
            case "collation_connection": collation = field
            case "database collation": databaseCollation = field
            case "time_zone": timeZone = field
            default: break
            }
            // A character that is lost in a definition changes what it does.
            if case .bytes(let data) = value, String(validating: data, as: UTF8.self) == nil { throw UntrustedDefinition(kind: kind, name: name) }
        }
        guard let text else { return nil }
        guard text.utf8.count <= Self.maximumLength, StatementCode.isOneStatement(text, sqlMode: sqlMode ?? "", hasBody: kind.isCode),
              SQLVersionComments.keepMeaning(of: text, sqlMode: sqlMode ?? ""), Self.creates(kind, name, in: database, text),
              (collation ?? "x").isWord else { throw UntrustedDefinition(kind: kind, name: name) }
        self.kind = kind
        self.name = name
        self.text = text
    }

    /// Whether the text creates the object that was asked for, and nothing else, in any server that can get the file. A server can write the
    /// names with other letters than its lists, if it takes both as the same.
    private static func creates(_ kind: Kind, _ name: String, in database: String, _ text: String) -> Bool {
        guard let heads = try? StatementHead.all(Data(text.utf8), .utf8) else { return false }
        return heads.allSatisfy { head in
            guard head.verb == "CREATE", head.kind == kind.rawValue, head.lastName?.lowercased() == name.lowercased() else { return false }
            // The table of a trigger too. What a MERGE table joins can be in another database.
            let databases = kind == .table ? [head.qualifier].compactMap(\.self) : Array(head.databases.keys)
            return databases.allSatisfy { $0.lowercased() == database.lowercased() }
        }
    }

    /// The same, for when there is something in its place already.
    var replacingExisting: ObjectDefinition {
        guard let verb = StatementCode(text).tokens.first,
              let end = String.Index(utf16Offset: verb.range.upperBound, in: text).samePosition(in: text) else { return self }
        var copy = self
        copy.text.insert(contentsOf: " OR REPLACE", at: end)
        return copy
    }

    /// How many columns a table has. Each one starts with its name, and what is not a column starts with a word.
    var columnCount: Int {
        var count = 0, depth = 0, isAtStart = false
        for token in StatementCode(text).tokens {
            if token.isSymbol("(") {
                depth += 1
                isAtStart = depth == 1
            } else if token.isSymbol(")") {
                depth -= 1
                if depth == 0 { break }
            } else {
                if isAtStart, token.token.kind == .quotedIdentifier { count += 1 }
                isAtStart = depth == 1 && token.isSymbol(",")
            }
        }
        return count
    }

    /// In a tablespace that somebody created, and not in one of the ones that every server has.
    var usesTablespace: Bool {
        let tokens = StatementCode(text).tokens
        return zip(tokens, tokens.dropFirst()).contains { word, name in
            word.keyword == "TABLESPACE" && (name.token.kind == .word || name.token.kind == .quotedIdentifier)
                && !(name.token.name(in: .mysql) ?? "").hasPrefix("innodb_")
        }
    }
}
