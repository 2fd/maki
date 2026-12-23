import DBCore
import Foundation

/// A find filter with equality, dotted paths, `$and`, `$or` and the comparison operators.
struct DocumentFilter {
    private let fields: [String: JSONValue]

    init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fields = try trimmed.isEmpty ? [:] : JSONValue.parse(trimmed, allowsShellSyntax: true).fields else {
            throw DBError.syntax(message: "The filter must be a document, for example {status: \"active\"}.", position: nil)
        }
        self.fields = fields
    }

    func matches(_ document: JSONValue) throws -> Bool { try Self.matches(document, fields) }

    private static func matches(_ document: JSONValue, _ filter: [String: JSONValue]) throws -> Bool {
        try filter.allSatisfy { name, expected in
            guard name.hasPrefix("$") else { return try matches(field: value(at: name, in: document), expected) }
            guard ["$and", "$or"].contains(name), case .array(let items) = expected else { throw unknownOperator(name) }
            let branches = try items.map { item in
                guard let branch = item.fields else { throw unknownOperator(name) }
                return try matches(document, branch)
            }
            return name == "$and" ? !branches.contains(false) : branches.contains(true)
        }
    }

    private static func value(at path: String, in document: JSONValue) -> JSONValue? {
        path.split(separator: ".").reduce(document) { $0?.fields?[String($1)] }
    }

    private static func matches(field: JSONValue?, _ expected: JSONValue) throws -> Bool {
        let types: Set = ["$oid", "$date", "$numberDecimal"]
        guard let operators = expected.fields, let first = operators.keys.first, first.hasPrefix("$"), !types.contains(first) else {
            return equals(field, expected)
        }
        return try operators.allSatisfy { name, operand in
            switch name {
            case "$eq": return equals(field, operand)
            case "$ne": return !equals(field, operand)
            case "$gt": return compare(field, operand) == .orderedDescending
            case "$gte": return [.orderedDescending, .orderedSame].contains(compare(field, operand))
            case "$lt": return compare(field, operand) == .orderedAscending
            case "$lte": return [.orderedAscending, .orderedSame].contains(compare(field, operand))
            case "$exists": return (field != nil) == (operand != .bool(false))
            case "$in":
                guard case .array(let items) = operand else { throw unknownOperator(name) }
                return items.contains { equals(field, $0) }
            default: throw unknownOperator(name)
            }
        }
    }

    /// As in MongoDB, `null` matches a missing field and a value matches an array that contains it.
    private static func equals(_ field: JSONValue?, _ expected: JSONValue) -> Bool {
        guard let field else { return expected == .null }
        if field == expected || compare(field, expected) == .orderedSame { return true }
        if case .array(let items) = field { return items.contains { equals($0, expected) } }
        return false
    }

    /// `nil` when the types differ.
    private static func compare(_ field: JSONValue?, _ operand: JSONValue) -> ComparisonResult? {
        guard let left = field?.cell else { return nil }
        let right = operand.cell
        guard let leftText = left.value.displayText, let rightText = right.value.displayText else { return nil }
        if left.value.isNumeric, right.value.isNumeric {
            guard let leftNumber = Double(leftText), let rightNumber = Double(rightText) else { return nil }
            return leftNumber < rightNumber ? .orderedAscending : leftNumber > rightNumber ? .orderedDescending : .orderedSame
        }
        guard left.kind == right.kind, ![.json, .array].contains(left.kind) else { return nil }
        return leftText < rightText ? .orderedAscending : leftText > rightText ? .orderedDescending : .orderedSame
    }

    private static func unknownOperator(_ name: String) -> DBError {
        .server(ServerError(message: "unknown operator or operand: \(name)", code: "BadValue"))
    }
}
