import DBCore

/// A column of a table or of a result, or a part of a `STRUCT`. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/tables#TableFieldSchema
struct Field: Sendable, Hashable {
    let name: String
    /// The name that GoogleSQL uses: the service also says `INTEGER` or `RECORD`.
    let type: String
    let isRepeated: Bool
    let isRequired: Bool
    let fields: [Field]
    /// Of a `RANGE`.
    let element: String?
    let comment: String?
    let defaultValue: String?
    private let parameters: String

    /// BigQuery has 15 levels at most.
    private static let deepest = 32

    static func list(_ schema: Reply?) throws(DBError) -> [Field] { try list(schema, depth: 0) }

    private static func list(_ parent: Reply?, depth: Int) throws(DBError) -> [Field] {
        guard depth < deepest else { throw .protocolViolation("BigQuery sent a type with too many levels.") }
        var fields: [Field] = []
        for reply in parent?.objects("fields") ?? [] { fields.append(try Field(reply, depth: depth)) }
        return fields
    }

    private init(_ reply: Reply, depth: Int) throws(DBError) {
        name = reply.text("name") ?? ""
        let given = (reply.text("type") ?? "").uppercased()
        type = Self.names[given] ?? given
        let mode = reply.text("mode")?.uppercased()
        (isRepeated, isRequired) = (mode == "REPEATED", mode == "REQUIRED")
        fields = try Self.list(reply, depth: depth + 1)
        element = (reply.object("rangeElementType")?.text("type")?.uppercased()).map { Self.names[$0] ?? $0 }
        comment = reply.text("description").flatMap { $0.isEmpty ? nil : $0 }
        defaultValue = reply.text("defaultValueExpression")
        if let length = reply.integer("maxLength") { parameters = "(\(length))" } else if let precision = reply.integer("precision") {
            parameters = "(\(precision)\(reply.integer("scale").map { ", \($0)" } ?? ""))"
        } else { parameters = "" }
    }

    private static let names = ["INTEGER": "INT64", "FLOAT": "FLOAT64", "BOOLEAN": "BOOL", "RECORD": "STRUCT", "DECIMAL": "NUMERIC", "BIGDECIMAL": "BIGNUMERIC"]

    /// As in a `CREATE TABLE`: `ARRAY<STRUCT<sku STRING, amount NUMERIC(10, 2)>>`
    var typeName: String { isRepeated ? "ARRAY<\(elementTypeName)>" : elementTypeName }

    private var elementTypeName: String {
        switch type {
        case "STRUCT": "STRUCT<\(fields.map { $0.name.isEmpty ? $0.typeName : "\($0.name) \($0.typeName)" }.joined(separator: ", "))>"
        case "RANGE": element.map { "RANGE<\($0)>" } ?? type
        default: type + parameters
        }
    }

    var kind: ValueKind {
        if isRepeated { return .array }
        return switch type {
        case "STRING": .text
        case "INT64": .integer
        case "FLOAT64", "NUMERIC", "BIGNUMERIC": .decimal
        case "BOOL": .boolean
        case "DATE", "TIME", "DATETIME", "TIMESTAMP": .temporal
        case "JSON", "STRUCT": .json
        case "BYTES": .binary
        default: .other
        }
    }

    var resultColumn: ResultColumn { ResultColumn(name: name, typeName: typeName, kind: kind) }

    /// Never with a key, not even the one that the table declares: BigQuery does not enforce it, and the grid would let edit the rows (BQ-6).
    var columnInfo: ColumnInfo {
        ColumnInfo(name: name, typeName: typeName, kind: kind, isNullable: !isRequired && !isRepeated, defaultValue: defaultValue, comment: comment)
    }
}
