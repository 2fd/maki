import DBCore
import Foundation

/// Extended JSON as a tree. Objects lose the order of their fields, so documents also keep their original text.
enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// The limit of MongoDB. Deeper trees could also overflow the stack of a task.
    private static let maximumDepth = 100

    /// `allowsShellSyntax` accepts `{status: 'active'}` as in the MongoDB shell, without calls such as `ObjectId()`.
    static func parse(_ text: String, allowsShellSyntax: Bool = false) throws -> JSONValue {
        let options: JSONSerialization.ReadingOptions = allowsShellSyntax ? [.fragmentsAllowed, .json5Allowed] : .fragmentsAllowed
        guard let tree = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: options), let value = JSONValue(tree, level: 1) else {
            throw DBError.syntax(message: "The document is not valid JSON, or has more than \(maximumDepth) levels.", position: nil)
        }
        return value
    }

    /// `nil` when the tree is too deep.
    private init?(_ tree: Any, level: Int) {
        guard level <= Self.maximumDepth else { return nil }
        switch tree {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { self = .bool(number.boolValue)
            } else if !CFNumberIsFloatType(number), let integer = Int64(exactly: number) { self = .int(integer)
            } else { self = .double(number.doubleValue) }
        case let text as String:
            self = .string(text)
        case let items as [Any]:
            let values = items.compactMap { JSONValue($0, level: level + 1) }
            guard values.count == items.count else { return nil }
            self = .array(values)
        case let fields as [String: Any]:
            let values = fields.compactMapValues { JSONValue($0, level: level + 1) }
            guard values.count == fields.count else { return nil }
            self = .object(values)
        default:
            self = .null
        }
    }

    /// Compact, with the fields in alphabetical order.
    var text: String {
        switch self {
        case .null: "null"
        case .bool(let value): value ? "true" : "false"
        case .int(let value): String(value)
        case .double(let value): value.description
        case .string(let value): Self.quoted(value)
        case .array(let items): "[" + items.map(\.text).joined(separator: ",") + "]"
        case .object(let fields): "{" + fields.sorted { $0.key < $1.key }.map { Self.quoted($0.key) + ":" + $0.value.text }.joined(separator: ",") + "}"
        }
    }

    private static func quoted(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        // Encoding a string cannot fail.
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    var fields: [String: JSONValue]? {
        if case .object(let fields) = self { fields } else { nil }
    }

    /// The payload of `{"$oid": …}`, `{"$date": …}` and the like.
    func extended(_ type: String) -> String? {
        guard let fields, fields.count == 1, case .string(let text)? = fields[type] else { return nil }
        return text
    }

    /// How a field looks in the grid, with the type name that MongoDB gives it.
    var cell: (value: DBValue, typeName: String, kind: ValueKind) {
        switch self {
        case .null: return (.null, "null", .other)
        case .bool(let value): return (.bool(value), "bool", .boolean)
        case .int(let value): return (.int(value), "int", .integer)
        case .double(let value): return (.double(value), "double", .decimal)
        case .string(let value): return (.text(value), "string", .text)
        case .array: return (.json(text), "array", .array)
        case .object:
            if let id = extended("$oid") { return (.text(id), "objectId", .other) }
            if let date = extended("$date") { return (.temporal(date), "date", .temporal) }
            if let number = extended("$numberDecimal") { return (.decimal(number), "decimal", .decimal) }
            return (.json(text), "object", .json)
        }
    }
}
