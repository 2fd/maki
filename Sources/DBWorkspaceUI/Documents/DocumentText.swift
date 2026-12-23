import DBCore
import DBLanguage
import Foundation

/// How a document looks as text: Extended JSON that comes back with the same types (DOC-3).
extension MongoDocument {
    /// For the server and for the changes that wait.
    var editableJSON: String { extendedJSON(.editable) }
    /// For people.
    var prettyJSON: String { extendedJSON(.editable, pretty: true) }

    /// What the grid shows of it. A field without a column is only in the JSON, and a missing one is NULL.
    func cells(for columns: [ColumnInfo]) -> [DBValue] { columns.map { self[$0.name].map(DBValue.init) ?? .null } }
}

extension DBValue {
    /// The same cell that the driver makes, for a document that has not been in the server yet.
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
        case .date(let milliseconds): Self.dateText(milliseconds).map(DBValue.temporal) ?? .json(value.extendedJSON())
        case .binary(let data, let subtype): subtype == 4 && data.count == 16 ? .text(Self.uuid(data)) : .bytes(data)
        case .document, .array, .regex, .javascript, .javascriptWithScope, .timestamp, .minKey, .maxKey, .dbPointer: .json(value.extendedJSON())
        }
    }

    /// `1965-03-01T00:00:00Z`, as the driver writes it. `nil` outside the years 1 to 9999.
    private static func dateText(_ milliseconds: Int64) -> String? {
        guard (-62_135_596_800_000...253_402_300_799_999).contains(milliseconds) else { return nil }
        // Extended JSON has a text only from 1970. The calendar repeats every 400 years, so an older date is the same one 2000 years later.
        let shift: Int64 = milliseconds < 0 ? 5 : 0
        let start = #"{"$date":""#, text = MongoValue.date(milliseconds: milliseconds + shift * 146_097 * 86_400_000).extendedJSON()
        guard text.hasPrefix(start) else { return nil }
        let date = text.dropFirst(start.count).dropLast(2)
        guard shift > 0, let year = Int(date.prefix(4)) else { return String(date) }
        let digits = String(year - 2_000)
        return String(repeating: "0", count: 4 - digits.count) + digits + date.dropFirst(4)
    }

    private static func uuid(_ data: Data) -> String {
        let digits = data.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }
        return [0..<4, 4..<6, 6..<8, 8..<10, 10..<16].map { digits[$0].joined() }.joined(separator: "-")
    }
}

/// Fields whose type is not the same in two versions of a document. A date that becomes a text is easy to do by mistake, and hard to
/// notice later.
struct TypeChange: Equatable, Sendable {
    let path: String, old: String, new: String

    static let maximumCount = 5

    static func between(_ old: MongoDocument, _ new: MongoDocument) -> [TypeChange] {
        var changes: [TypeChange] = []
        var pending: [(path: String, old: MongoValue, new: MongoValue)] = [("", .document(old), .document(new))]
        while let pair = pending.popLast(), changes.count < maximumCount {
            switch (pair.old, pair.new) {
            case (.document(let old), .document(let new)):
                let prefix = pair.path.isEmpty ? "" : pair.path + "."
                pending += new.reversed().compactMap { field in old[field.key].map { (prefix + field.key, $0, field.value) } }
            // With another number of elements, the positions do not say which one is which.
            case (.array(let old), .array(let new)) where old.count == new.count:
                pending += zip(old, new).enumerated().reversed().map { ("\(pair.path).\($0.offset)", $0.element.0, $0.element.1) }
            // Any field can become null, or stop being it.
            case (.null, _), (_, .null): break
            case (let old, let new): if old.typeName != new.typeName { changes.append(TypeChange(path: pair.path, old: old.typeName, new: new.typeName)) }
            }
        }
        return changes
    }
}
