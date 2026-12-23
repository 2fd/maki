import Foundation

/// Statements for browsing and editing a table (DAT-2…DAT-5). `columns` may be empty when they are not known yet; then every
/// filter value is sent as text and the server converts it.
public struct SQLBuilder: Sendable {
    public let dialect: SQLDialect
    public init(dialect: SQLDialect) { self.dialect = dialect }

    /// When the user sorts, the primary key breaks ties, so that pages do not repeat or skip rows.
    public func browse(_ request: BrowseRequest, columns: [ColumnInfo] = []) throws -> String {
        var clauses = ["SELECT \(dialect.writer.browsedColumns(columns)) FROM \(dialect.quotedName(of: request.object))"]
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
            return try resolved(identity).map { "\(dialect.writer.comparableNumber($0.name, column: $0.column) ?? $0.name) = \($0.literal)" }.joined(separator: " AND ")
        }

        return try changes.changes.map { change in
            switch change {
            case .insert(let values):
                let pairs = try resolved(values)
                if pairs.isEmpty { return try dialect.writer.insertOfDefaults(into: table) }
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
        func match(_ place: TextPlace, isNegated: Bool = false) throws -> String {
            guard !condition.value.isEmpty else { throw DBError.syntax(message: "Type a value to filter “\(condition.column.excerpt)”.", position: nil) }
            return try dialect.writer.match(name, contains: condition.value, place, isNegated: isNegated)
        }
        switch condition.op {
        case .isNull: return "\(name) IS NULL"
        case .isNotNull: return "\(name) IS NOT NULL"
        case .equals: return try compare("=")
        case .notEquals: return try compare("<>")
        case .lessThan: return try compare("<")
        case .lessOrEqual: return try compare("<=")
        case .greaterThan: return try compare(">")
        case .greaterOrEqual: return try compare(">=")
        case .contains: return try match(.anywhere)
        case .notContains: return try match(.anywhere, isNegated: true)
        case .startsWith: return try match(.start)
        case .endsWith: return try match(.end)
        case .inList:
            let items = Self.listItems(condition.value)
            guard !items.isEmpty else { throw DBError.syntax(message: "Type the values for “\(condition.column.excerpt)” separated by commas.", position: nil) }
            let literals = try items.map { try operand($0, condition: condition, column: column) }
            return "\(comparable(name, column: column)) IN (\(literals.joined(separator: ", ")))"
        }
    }

    /// JSON has no useful equality with text.
    private func comparable(_ name: String, column: ColumnInfo?) -> String {
        guard let column else { return name }
        if let number = dialect.writer.comparableNumber(name, column: column) { return number }
        return column.kind == .json ? dialect.writer.comparableJSON(name, column: column) ?? name : name
    }

    private func operand(_ text: String, condition: FilterCondition, column: ColumnInfo?) throws -> String {
        guard let column else { return try dialect.textLiteral(text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let operand = try dialect.writer.specialOperand(trimmed, column: column) { return operand }
        switch column.kind {
        case .integer, .decimal:
            if NumberText.isSQLNumber(trimmed) { return try dialect.literal(.decimal(trimmed), for: column) }
            let message = trimmed.isEmpty ? "Type a number to filter “\(column.name.excerpt)”." : "“\(trimmed.excerpt)” is not a number, and “\(column.name.excerpt)” is numeric."
            throw DBError.syntax(message: message, position: nil)
        case .boolean:
            guard let flag = ValueParser.boolean(trimmed) else {
                throw DBError.syntax(message: "Type true or false to filter “\(column.name.excerpt)”.", position: nil)
            }
            return try dialect.literal(.bool(flag), for: column)
        case .binary:
            return try dialect.literal(ValueParser.hexadecimal(trimmed).map(DBValue.bytes) ?? .text(text), for: column)
        case .json where dialect.writer.comparableJSON("", column: column) != nil:
            return try dialect.textLiteral(text)
        case .json, .temporal, .uuid:
            return try dialect.literal(.text(trimmed), for: column)
        case .text, .enumeration, .array, .other:
            return try dialect.textLiteral(text)
        }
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
