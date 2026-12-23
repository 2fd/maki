import DBCore
import DBDesign
import Foundation

/// What the filter bar has written, applied or not (DAT-3).
struct FilterDraft: Equatable {
    enum Mode: Hashable { case conditions, text }

    var mode = Mode.conditions
    var conditions: [FilterCondition] = []
    var matchesAll = true
    /// A `WHERE` body, or a find filter for MongoDB.
    var text = ""

    /// What the server gets.
    var rowFilter: RowFilter {
        switch mode {
        case .conditions:
            let enabled = conditions.filter(\.isEnabled)
            return enabled.isEmpty ? .none : .conditions(enabled, matchAll: matchesAll)
        case .text:
            return text.allSatisfy(\.isWhitespace) ? .none : .raw(text)
        }
    }

    /// Adds a condition after another one, for the same column.
    @discardableResult
    mutating func addCondition(after id: FilterCondition.ID? = nil, column: String) -> FilterCondition.ID {
        let index = conditions.firstIndex { $0.id == id }
        let new = FilterCondition(column: index.map { conditions[$0].column } ?? column)
        conditions.insert(new, at: index.map { $0 + 1 } ?? conditions.endIndex)
        return new.id
    }

    /// Replaces the conditions on that column with the exact value of a cell.
    mutating func match(_ value: DBValue, column: String) {
        if mode == .text { (mode, conditions) = (.conditions, []) }
        conditions.removeAll { $0.column == column || ($0.value.isEmpty && $0.op.needsValue) }
        conditions.append(FilterCondition(column: column, op: value.isNull ? .isNull : .equals, value: value.displayText ?? ""))
    }

    /// Changing the column keeps the operator if it makes sense there.
    mutating func setColumn(_ column: ColumnInfo, of id: FilterCondition.ID) {
        guard let index = conditions.firstIndex(where: { $0.id == id }) else { return }
        conditions[index].column = column.name
        if !FilterOperator.options(for: column.kind).contains(conditions[index].op) { conditions[index].op = .equals }
    }
}

extension RowFilter {
    /// Number shown next to the filter button.
    var partCount: Int {
        switch self {
        case .none: 0
        case .conditions(let conditions, _): conditions.count
        case .raw: 1
        }
    }
}

extension FilterOperator {
    /// The useful ones for a type, the most common first.
    static func options(for kind: ValueKind) -> [FilterOperator] {
        let order: [FilterOperator] = [.lessThan, .lessOrEqual, .greaterThan, .greaterOrEqual]
        let presence: [FilterOperator] = [.isNull, .isNotNull]
        switch kind {
        case .text, .other: return [.equals, .notEquals, .contains, .notContains, .startsWith, .endsWith, .inList] + order + presence
        case .integer, .decimal, .temporal: return [.equals, .notEquals] + order + [.inList, .contains] + presence
        case .uuid, .enumeration: return [.equals, .notEquals, .inList, .contains, .startsWith] + presence
        case .boolean: return [.equals, .notEquals] + presence
        case .json, .array: return [.contains, .notContains, .equals, .notEquals] + presence
        case .binary: return [.equals, .notEquals] + presence
        }
    }

    var title: String {
        switch self {
        case .equals: "="
        case .notEquals: "≠"
        case .lessThan: "<"
        case .lessOrEqual: "≤"
        case .greaterThan: ">"
        case .greaterOrEqual: "≥"
        default: spokenTitle
        }
    }

    /// Without symbols, for VoiceOver.
    var spokenTitle: String {
        switch self {
        case .equals: "is equal to"
        case .notEquals: "is not equal to"
        case .lessThan: "is less than"
        case .lessOrEqual: "is less than or equal to"
        case .greaterThan: "is greater than"
        case .greaterOrEqual: "is greater than or equal to"
        case .contains: "contains"
        case .notContains: "does not contain"
        case .startsWith: "starts with"
        case .endsWith: "ends with"
        case .inList: "is one of"
        case .isNull: "is NULL"
        case .isNotNull: "is not NULL"
        }
    }
}
