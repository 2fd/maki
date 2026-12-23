import DBCore
import DBLanguage
import Foundation

/// Lays documents out as rows: one column for each top level field, in the order they appear, `_id` first.
struct DocumentGrid {
    /// Documents with unrelated fields would need rows × fields cells.
    static let maximumColumns = 500

    private var columns: [TypeSummary] = []
    private var indexes: [String: Int] = [:]
    private var hasHiddenColumns = false
    private(set) var rows: [ResultRow] = []
    private var documents: [String] = []

    mutating func append(_ document: MongoDocument) {
        var row = ResultRow(repeating: .null, count: columns.count)
        var seen: Set<Int> = []
        for field in document {
            guard let index = indexes[field.key] else {
                guard columns.count < Self.maximumColumns else {
                    hasHiddenColumns = true
                    continue
                }
                indexes[field.key] = columns.count
                seen.insert(columns.count)
                columns.append(TypeSummary(name: field.key, first: field.value))
                row.append(DBValue(field.value))
                continue
            }
            // A server can repeat a key; the first one counts, as in the server's own queries.
            guard seen.insert(index).inserted else { continue }
            columns[index].add(field.value)
            row[index] = DBValue(field.value)
        }
        rows.append(row)
        documents.append(document.extendedJSON(.editable))
    }

    /// Consumes the grid: with many rows, a copy would double the memory.
    consuming func result() -> ResultSet {
        let width = columns.count
        let identity = indexes["_id"] ?? 0
        for index in rows.indices {
            rows[index].append(contentsOf: repeatElement(.null, count: width - rows[index].count))
            if identity > 0 { rows[index].insert(rows[index].remove(at: identity), at: 0) }
        }
        if identity > 0 { columns.insert(columns.remove(at: identity), at: 0) }
        return ResultSet(columns: columns.map(\.resultColumn), rows: rows,
                         notices: hasHiddenColumns ? ["Only the first \(Self.maximumColumns) fields have a column. The documents are complete."] : [],
                         documents: documents)
    }
}

/// The types seen in one field.
struct TypeSummary {
    let name: String
    private var types: [String] = []

    init(name: String, first value: MongoValue) {
        self.name = name
        add(value)
    }

    mutating func add(_ value: MongoValue) {
        let type = value.columnType
        // Almost always the last one again.
        if value != .null, types.last != type, !types.contains(type) { types.append(type) }
    }

    /// `int`, or `int | string` when documents differ.
    var typeName: String { types.isEmpty ? "null" : types.joined(separator: " | ") }

    var kind: ValueKind {
        let kinds = Set(types.map(Self.kind))
        if let kind = kinds.first, kinds.count == 1 { return kind }
        return !kinds.isEmpty && kinds.isSubset(of: [.integer, .decimal]) ? .decimal : .other
    }

    var resultColumn: ResultColumn { ResultColumn(name: name, typeName: typeName, kind: kind) }

    private static func kind(of type: String) -> ValueKind {
        switch type {
        case "string", "symbol": .text
        case "int", "long": .integer
        case "double", "decimal": .decimal
        case "bool": .boolean
        case "date": .temporal
        case "object", "array": .json
        case "uuid": .uuid
        case "binData": .binary
        default: .other
        }
    }
}

extension MongoValue {
    /// `typeName`, with UUIDs apart from other binary data.
    var columnType: String {
        if case .binary(let data, subtype: 4) = self, data.count == 16 { return "uuid" }
        return typeName
    }
}

extension DBValue {
    init(_ value: MongoValue) {
        self = switch value {
        case .null, .undefined: .null
        case .double(let number): .double(number)
        case .string(let text), .symbol(let text): .text(text)
        case .bool(let flag): .bool(flag)
        case .int32(let number): .int(Int64(number))
        case .int64(let number): .int(number)
        case .decimal128(let number): .decimal(number.description)
        case .objectID(let id): .text(id.description)
        case .date(let milliseconds): BSONDate.text(milliseconds: milliseconds).map(DBValue.temporal) ?? .json(value.extendedJSON())
        case .binary(let data, let subtype): subtype == 4 ? BSONUUID.text(data).map(DBValue.text) ?? .bytes(data) : .bytes(data)
        case .document, .array, .regex, .javascript, .javascriptWithScope, .timestamp, .minKey, .maxKey, .dbPointer: .json(value.extendedJSON())
        }
    }
}

enum BSONUUID {
    /// The standard order of bytes, which only subtype 4 guarantees.
    static func text(_ data: Data) -> String? {
        guard data.count == 16 else { return nil }
        let digits = data.map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }
        return [0..<4, 4..<6, 6..<8, 8..<10, 10..<16].map { digits[$0].joined() }.joined(separator: "-")
    }
}

enum BSONDate {
    private static let day: Int64 = 86_400_000

    /// `1969-07-20T20:17:40Z`, with milliseconds when there are any. `nil` outside the years 1 to 9999.
    static func text(milliseconds: Int64) -> String? {
        guard (-62_135_596_800_000...253_402_300_799_999).contains(milliseconds) else { return nil }
        let time = (milliseconds % day + day) % day
        // Civil date from days, from Howard Hinnant's "chrono-compatible low-level date algorithms".
        let days = (milliseconds - time) / day + 719_468
        let era = days / 146_097, dayOfEra = days % 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)

        let date = "\(padded(year, 4))-\(padded(month, 2))-\(padded(dayOfYear - (153 * shifted + 2) / 5 + 1, 2))"
        let clock = [time / 3_600_000, time / 60_000 % 60, time / 1000 % 60].map { padded($0, 2) }.joined(separator: ":")
        return "\(date)T\(clock)\(time % 1000 == 0 ? "" : "." + padded(time % 1000, 3))Z"
    }

    private static func padded(_ number: Int64, _ width: Int) -> String {
        let text = String(number)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
}
