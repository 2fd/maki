import Foundation

/// Statements for browsing and editing a table (DAT-2…DAT-5). `columns` may be empty when they are not known yet; then every
/// filter value is sent as text and the server converts it.
public struct SQLBuilder: Sendable {
    public let dialect: SQLDialect
    public init(dialect: SQLDialect) { self.dialect = dialect }

    /// When the user sorts, the primary key breaks ties, so that pages do not repeat or skip rows.
    public func browse(_ request: BrowseRequest, columns: [ColumnInfo] = []) throws -> String {
        var clauses = ["SELECT * FROM \(dialect.quotedName(of: request.object))"]
        if let condition = try whereBody(request.filter, columns: columns) { clauses.append("WHERE \(condition)") }
        if !request.sort.isEmpty {
            let sorted = Set(request.sort.map(\.column))
            let tieBreakers = columns.filter { $0.isPrimaryKey && !sorted.contains($0.name) }.map { SortOrder(column: $0.name) }
            let terms = (request.sort + tieBreakers).map { "\(dialect.quotedIdentifier($0.column)) \($0.ascending ? "ASC" : "DESC")" }
            clauses.append("ORDER BY \(terms.joined(separator: ", "))")
        }
        clauses.append("LIMIT \(max(0, request.limit))")
        if request.offset > 0 { clauses.append("OFFSET \(request.offset)") }
        return clauses.joined(separator: " ")
    }

    public func count(_ object: ObjectRef, filter: RowFilter = .none, columns: [ColumnInfo] = []) throws -> String {
        let condition = try whereBody(filter, columns: columns)
        return "SELECT COUNT(*) FROM \(dialect.quotedName(of: object))" + (condition.map { " WHERE \($0)" } ?? "")
    }

    /// One statement per change, in order. Each update and delete must affect exactly one row (DAT-5).
    public func statements(for changes: ChangeSet) throws -> [String] {
        let table = dialect.quotedName(of: changes.object)
        let columns = Dictionary(changes.columns.enumerated().map { ($1.name, (order: $0, info: $1)) }) { first, _ in first }

        func resolved(_ values: [String: DBValue]) throws -> [(name: String, literal: String, column: ColumnInfo)] {
            try values
                .map { name, value in
                    guard let column = columns[name] else { throw DBError.unsupported("The table has no column “\(name.excerpt)”.") }
                    return (column.order, dialect.quotedIdentifier(name), try dialect.literal(value, for: column.info), column.info)
                }
                .sorted { $0.0 < $1.0 }
                .map { ($0.1, $0.2, $0.3) }
        }
        func identified(by identity: [String: DBValue]) throws -> String {
            // Without this, the statement would change the whole table.
            guard !identity.isEmpty, !identity.values.contains(.null) else { throw DBError.unsupported("The row has no key that identifies it.") }
            return try resolved(identity).map { "\(shownNumber($0.name, column: $0.column) ?? $0.name) = \($0.literal)" }.joined(separator: " AND ")
        }

        return try changes.changes.map { change in
            switch change {
            case .insert(let values):
                let pairs = try resolved(values)
                if pairs.isEmpty { return dialect == .postgres ? "INSERT INTO \(table) DEFAULT VALUES" : "INSERT INTO \(table) () VALUES ()" }
                return Self.insert(into: table, columns: pairs.map(\.name), literals: pairs.map(\.literal))
            case .update(let identity, let values):
                guard !values.isEmpty else { throw DBError.unsupported("The update changes no column.") }
                let assignments = try resolved(values).map { "\($0.name) = \($0.literal)" }.joined(separator: ", ")
                return "UPDATE \(table) SET \(assignments) WHERE \(try identified(by: identity))"
            case .delete(let identity):
                return "DELETE FROM \(table) WHERE \(try identified(by: identity))"
            case .insertDocument, .replaceDocument:
                throw DBError.unsupported("SQL tables do not store documents.")
            }
        }
    }

    static func insert(into table: String, columns: [String], literals: [String]) -> String {
        "INSERT INTO \(table) (\(columns.joined(separator: ", "))) VALUES (\(literals.joined(separator: ", ")))"
    }

    // MARK: Filters

    private func whereBody(_ filter: RowFilter, columns: [ColumnInfo]) throws -> String? {
        switch filter {
        case .none:
            return nil
        case .raw(let text):
            return try RawFilter.validated(text, dialect: dialect).map { "(\($0))" }
        case .conditions(let conditions, let matchAll):
            let terms = try conditions.filter(\.isEnabled).map { condition in
                try term(condition, column: columns.first { $0.name == condition.column })
            }
            return terms.isEmpty ? nil : terms.joined(separator: matchAll ? " AND " : " OR ")
        }
    }

    private func term(_ condition: FilterCondition, column: ColumnInfo?) throws -> String {
        guard !condition.column.isEmpty else { throw DBError.syntax(message: "Choose a column for the filter.", position: nil) }
        let name = dialect.quotedIdentifier(condition.column)
        func compare(_ symbol: String) throws -> String {
            "\(comparable(name, column: column)) \(symbol) \(try operand(condition.value, condition: condition, column: column))"
        }
        func match(_ symbol: String, prefix: String, suffix: String) throws -> String {
            guard !condition.value.isEmpty else { throw DBError.syntax(message: "Type a value to filter “\(condition.column.excerpt)”.", position: nil) }
            // Postgres has no LIKE for other types. ILIKE behaves like the default collations of MySQL.
            let subject = dialect == .postgres ? "\(name)::text" : name
            return "\(subject) \(symbol) \(try pattern(condition.value, prefix: prefix, suffix: suffix))"
        }
        let like = dialect == .postgres ? "ILIKE" : "LIKE"
        switch condition.op {
        case .isNull: return "\(name) IS NULL"
        case .isNotNull: return "\(name) IS NOT NULL"
        case .equals: return try compare("=")
        case .notEquals: return try compare("<>")
        case .lessThan: return try compare("<")
        case .lessOrEqual: return try compare("<=")
        case .greaterThan: return try compare(">")
        case .greaterOrEqual: return try compare(">=")
        case .contains: return try match(like, prefix: "%", suffix: "%")
        case .notContains: return try match("NOT \(like)", prefix: "%", suffix: "%")
        case .startsWith: return try match(like, prefix: "", suffix: "%")
        case .endsWith: return try match(like, prefix: "%", suffix: "")
        case .inList:
            let items = Self.listItems(condition.value)
            guard !items.isEmpty else { throw DBError.syntax(message: "Type the values for “\(condition.column.excerpt)” separated by commas.", position: nil) }
            let literals = try items.map { try operand($0, condition: condition, column: column) }
            return "\(comparable(name, column: column)) IN (\(literals.joined(separator: ", ")))"
        }
    }

    /// JSON has no useful equality with text: Postgres `json` has none at all.
    private func comparable(_ name: String, column: ColumnInfo?) -> String {
        guard let column else { return name }
        if let number = shownNumber(name, column: column) { return number }
        guard column.kind == .json, !isJSONB(column) else { return name }
        return dialect == .postgres ? "\(name)::text" : "CAST(\(name) AS CHAR)"
    }

    /// MySQL widens a FLOAT to compare it, so 3.14 never equals the 3.14 that a column stores. As text the column has the digits
    /// that the grid shows, and MySQL compares a text with a number by value. `CAST(3.14 AS FLOAT)` fails before MySQL 8.0.17.
    private func shownNumber(_ name: String, column: ColumnInfo) -> String? {
        guard dialect == .mysql, column.kind == .decimal,
              SQLDialect.baseType(column.typeName).split(separator: " ").first == "float" else { return nil }
        return "CONCAT(\(name))"
    }

    private func isJSONB(_ column: ColumnInfo) -> Bool { dialect == .postgres && column.typeName.lowercased() == "jsonb" }

    private func operand(_ text: String, condition: FilterCondition, column: ColumnInfo?) throws -> String {
        guard let column else { return try dialect.textLiteral(text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch column.kind {
        case .integer, .decimal:
            if NumberText.isSQLNumber(trimmed) { return try dialect.literal(.decimal(trimmed), for: column) }
            if dialect == .postgres, column.kind == .decimal, ["nan", "infinity", "-infinity"].contains(trimmed.lowercased()) {
                return try dialect.textLiteral(trimmed)
            }
            let message = trimmed.isEmpty ? "Type a number to filter “\(column.name.excerpt)”." : "“\(trimmed.excerpt)” is not a number, and “\(column.name.excerpt)” is numeric."
            throw DBError.syntax(message: message, position: nil)
        case .boolean:
            guard let flag = ValueParser.boolean(trimmed) else {
                throw DBError.syntax(message: "Type true or false to filter “\(column.name.excerpt)”.", position: nil)
            }
            return try dialect.literal(.bool(flag), for: column)
        case .binary:
            return try dialect.literal(ValueParser.hexadecimal(trimmed).map(DBValue.bytes) ?? .text(text), for: column)
        case .json where !isJSONB(column):
            return try dialect.textLiteral(text)
        case .json, .temporal, .uuid:
            return try dialect.literal(.text(trimmed), for: column)
        case .other where dialect == .mysql && SQLDialect.baseType(column.typeName) == "bit":
            // As quoted text, MySQL compares the bits 101 as one hundred and one.
            return try dialect.literal(ValueParser.bits(trimmed), for: column)
        case .text, .enumeration, .array, .other:
            return try dialect.textLiteral(text)
        }
    }

    /// `%`, `_` and `\` in the value stand for themselves. `!` is the escape character because, unlike `\`, no server setting
    /// changes how a string with it is read.
    private func pattern(_ value: String, prefix: String, suffix: String) throws -> String {
        let needsEscape = value.unicodeScalars.contains { $0 == "%" || $0 == "_" || $0 == "\\" }
        let body = needsEscape ? value.replacingScalars { "%_!".unicodeScalars.contains($0) ? "!\($0)" : nil } : value
        return try dialect.textLiteral(prefix + body + suffix) + (needsEscape ? " ESCAPE '!'" : "")
    }

    /// `a, 'b, c', "d"` → `a` · `b, c` · `d`. Empty items count only when quoted.
    private static func listItems(_ text: String) -> [String] {
        var items: [String] = []
        var rest = text.scalars.trimmingBlanks()
        while let first = rest.first {
            if first == "'" || first == "\"", let (item, end) = quotedItem(rest, quote: first) {
                items.append(item)
                rest = rest[end...].dropFirst().trimmingBlanks()
            } else {
                let comma = rest.firstIndex(of: ",") ?? rest.endIndex
                let item = rest[..<comma].trimmingBlanks()
                if !item.isEmpty { items.append(String(item)) }
                rest = rest[comma...].dropFirst().trimmingBlanks()
            }
        }
        return items
    }

    /// `end` is the comma after the item. `nil` when the quote does not wrap a whole item, as in `'70s`.
    private static func quotedItem(_ text: Scalars, quote: Unicode.Scalar) -> (item: String, end: Int)? {
        var item = String.UnicodeScalarView()
        var index = text.startIndex + 1
        while index < text.endIndex {
            if text[index] == quote {
                if index + 1 < text.endIndex, text[index + 1] == quote {
                    index += 1
                } else {
                    let next = text[(index + 1)...].firstIndex { !$0.isBlank } ?? text.endIndex
                    return next == text.endIndex || text[next] == "," ? (String(item), next) : nil
                }
            }
            item.append(text[index])
            index += 1
        }
        return nil
    }
}
