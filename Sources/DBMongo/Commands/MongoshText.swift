import DBLanguage
import Foundation

/// Writes commands the way mongosh reads them. `MongoQueryParser` reads this text back to the same values, so a preview
/// shows what runs and can be pasted in the editor (DAT-4).
enum MongoshText {
    /// `db.users`, or `db.getCollection("…")` for names that are not identifiers.
    static func collection(_ name: String) -> String {
        isIdentifier(name) ? "db.\(name)" : "db.getCollection(\(quoted(name)))"
    }

    static func value(_ value: MongoValue) -> String {
        switch value {
        case .document(let document):
            let fields = document.map { "\(isIdentifier($0.key, allowsDollar: true) ? $0.key : quoted($0.key)): \(self.value($0.value))" }
            return "{\(fields.joined(separator: ", "))}"
        case .array(let elements): return "[\(elements.map(self.value).joined(separator: ", "))]"
        case .objectID(let id): return "ObjectId(\"\(id)\")"
        case .int64(let number): return "NumberLong(\"\(number)\")"
        case .decimal128(let number): return "NumberDecimal(\"\(number)\")"
        case .date(let milliseconds):
            return BSONDate.text(milliseconds: milliseconds).map { "ISODate(\"\($0)\")" } ?? value.extendedJSON(.canonical)
        case .binary(let data, let subtype):
            if subtype == 4, let text = BSONUUID.text(data) { return "UUID(\"\(text)\")" }
            return "BinData(\(subtype), \"\(data.base64EncodedString())\")"
        case .timestamp(let seconds, let increment): return "Timestamp(\(seconds), \(increment))"
        case .minKey: return "MinKey()"
        case .maxKey: return "MaxKey()"
        case .double(let number) where !number.isFinite: return number.isNaN ? "NaN" : number < 0 ? "-Infinity" : "Infinity"
        case .double, .string, .bool, .null, .int32: return value.extendedJSON(.relaxed)
        case .regex, .javascript, .javascriptWithScope, .undefined, .dbPointer, .symbol: return value.extendedJSON(.canonical)
        }
    }

    static func quoted(_ text: String) -> String { MongoValue.string(text).extendedJSON() }

    private static func isIdentifier(_ text: String, allowsDollar: Bool = false) -> Bool {
        guard let first = text.utf8.first, !(0x30...0x39).contains(first) else { return false }
        return text.utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte | 0x20) || (0x30...0x39).contains(byte) || byte == 0x5F || allowsDollar && byte == 0x24
        }
    }
}
