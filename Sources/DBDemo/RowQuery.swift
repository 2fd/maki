import DBCore
import Foundation

/// Filters and sorts rows in memory with the semantics of a database server. A column that is not in `columns` reads as NULL.
struct RowQuery {
    let columns: [ColumnInfo]
    /// `true` for MySQL, whose default collations ignore case.
    let ignoresCase: Bool
    /// Where NULL goes in an ascending sort: first in MySQL and MongoDB, last in Postgres.
    let sortsNullFirst: Bool

    /// Positions in `rows` of the rows that match, in order.
    func positions(in rows: [ResultRow], filter: RowFilter, sort: [DBCore.SortOrder] = []) -> [Int] {
        let matching = rows.indices.filter { matches(rows[$0], filter) }
        let terms = sort.compactMap { order in index(of: order.column).map { (column: $0, ascending: order.ascending) } }
        guard !terms.isEmpty else { return Array(matching) }
        let keyed = matching.map { row in (row: row, keys: terms.map { key(of: rows[row][$0.column], in: columns[$0.column]) }) }
        return keyed.sorted { left, right in
            for (term, (leftKey, rightKey)) in zip(terms, zip(left.keys, right.keys)) {
                let order = compareForSort(leftKey, rightKey)
                if order != .orderedSame { return (order == .orderedAscending) == term.ascending }
            }
            return left.row < right.row
        }.map(\.row)
    }

    /// SQL equality: NULL equals nothing.
    func isEqual(_ left: DBValue, _ right: DBValue, in column: ColumnInfo) -> Bool {
        guard let left = key(of: left, in: column), let right = key(of: right, in: column) else { return false }
        return compare(left, right) == .orderedSame
    }

    private func index(of column: String) -> Int? { columns.firstIndex { $0.name == column } }

    // MARK: Filter

    private func matches(_ row: ResultRow, _ filter: RowFilter) -> Bool {
        guard case .conditions(let conditions, let matchAll) = filter else { return true }
        let active = conditions.filter(\.isEnabled)
        if active.isEmpty { return true }
        return matchAll ? active.allSatisfy { matches(row, $0) } : active.contains { matches(row, $0) }
    }

    private func matches(_ row: ResultRow, _ condition: FilterCondition) -> Bool {
        guard let index = index(of: condition.column) else { return condition.op == .isNull }
        let column = columns[index], value = row[index]
        guard let text = value.displayText, let key = key(of: value, in: column) else { return condition.op == .isNull }

        func compared(with operand: String) -> ComparisonResult? {
            self.key(of: .text(operand), in: column).map { compare(key, $0) }
        }
        func contains(_ options: String.CompareOptions = []) -> Bool {
            text.range(of: condition.value, options: options.union(.caseInsensitive)) != nil
        }
        switch condition.op {
        case .isNull: return false
        case .isNotNull: return true
        case .equals: return compared(with: condition.value) == .orderedSame
        case .notEquals: return compared(with: condition.value) != .orderedSame
        case .lessThan: return compared(with: condition.value) == .orderedAscending
        case .lessOrEqual: return compared(with: condition.value) != .orderedDescending
        case .greaterThan: return compared(with: condition.value) == .orderedDescending
        case .greaterOrEqual: return compared(with: condition.value) != .orderedAscending
        case .contains: return contains()
        case .notContains: return !contains()
        case .startsWith: return contains(.anchored)
        case .endsWith: return contains([.anchored, .backwards])
        case .inList: return Self.listItems(condition.value).contains { compared(with: $0) == .orderedSame }
        }
    }

    /// `a, 'b, c'` → `a` · `b, c`
    private static func listItems(_ text: String) -> [String] {
        var items: [String] = [], item = "", quote: Character?
        for character in text + "," {
            switch character {
            case quote: quote = nil
            case "'" where quote == nil && item.allSatisfy(\.isWhitespace), "\"" where quote == nil && item.allSatisfy(\.isWhitespace):
                quote = character
                item = ""
            case "," where quote == nil:
                items.append(item.trimmingCharacters(in: .whitespacesAndNewlines))
                item = ""
            default: item.append(character)
            }
        }
        // A quote that never closes is part of the text, as in `'70s`.
        if quote != nil { items = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
        return items.filter { !$0.isEmpty }
    }

    // MARK: Order

    private enum Key {
        case number(Decimal)
        case text(String)
    }

    /// `nil` for NULL. Operands typed by the user arrive as text and get the type of the column.
    private func key(of value: DBValue, in column: ColumnInfo) -> Key? {
        guard let text = value.displayText else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch column.kind {
        case .integer, .decimal:
            guard let number = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN else { return .text(trimmed) }
            return .number(number)
        case .boolean:
            return .number(["true", "t", "yes", "y", "on", "1"].contains(trimmed.lowercased()) ? 1 : 0)
        case .enumeration:
            return column.enumValues.firstIndex(of: trimmed).map { .number(Decimal($0)) } ?? .text(text)
        case .temporal:
            return .text(Self.moment(trimmed, isDay: column.typeName == "date"))
        case .uuid:
            return .text(trimmed.lowercased())
        case .text, .json, .binary, .array, .other:
            return .text(text)
        }
    }

    /// One notation for all timestamps, so that they sort as text. Demo dates are always UTC.
    private static func moment(_ text: String, isDay: Bool) -> String {
        var moment = text.replacing("T", with: " ")
        for suffix in ["Z", "+00:00", "+00"] where moment.hasSuffix(suffix) { moment.removeLast(suffix.count) }
        return !isDay && moment.count == 10 ? moment + " 00:00:00" : moment
    }

    private func compareForSort(_ left: Key?, _ right: Key?) -> ComparisonResult {
        switch (left, right) {
        case (nil, nil): .orderedSame
        case (nil, _): sortsNullFirst ? .orderedAscending : .orderedDescending
        case (_, nil): sortsNullFirst ? .orderedDescending : .orderedAscending
        case (let left?, let right?): compare(left, right)
        }
    }

    private func compare(_ left: Key, _ right: Key) -> ComparisonResult {
        switch (left, right) {
        case (.number(let left), .number(let right)):
            return order(left, right)
        case (.number, .text): return .orderedAscending
        case (.text, .number): return .orderedDescending
        case (.text(let left), .text(let right)):
            let folded = order(left.lowercased(), right.lowercased())
            return folded == .orderedSame && !ignoresCase ? order(left, right) : folded
        }
    }

    private func order<Value: Comparable>(_ left: Value, _ right: Value) -> ComparisonResult {
        left < right ? .orderedAscending : left > right ? .orderedDescending : .orderedSame
    }
}
