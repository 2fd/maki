import DBCore
import DBLanguage
import Foundation

/// Turns text and cell values of the app into BSON values.
enum LiteralText {
    /// Every value that a filter text can mean: a field with `42` may hold the number or the text. Quotes, or a literal such
    /// as `ObjectId("…")`, leave a single meaning.
    static func meanings(of text: String) -> [MongoValue] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = MongoObjectID(hex: trimmed) { return [.objectID(id), .string(text)] }
        if let id = uuid(trimmed) { return [id, .string(text)] }
        if let value = try? MongoValue(extendedJSON: trimmed) {
            // `NumberLong(5)` and `{"$numberLong": "5"}` can only be the value; `5` can also be text.
            let isExplicit = trimmed.hasSuffix(")") || trimmed.hasSuffix("}")
            switch value {
            case .double where !isExplicit:
                // The double nearest to 1.10 is not the decimal 1.10, and the server compares them exactly.
                return [value] + (MongoDecimal128(trimmed).map { [.decimal128($0)] } ?? []) + [.string(text)]
            case .int32, .int64, .bool, .null, .regex, .minKey, .maxKey: return isExplicit ? [value] : [value, .string(text)]
            default: return [value]
            }
        }
        if let date = date(trimmed) { return [date, .string(text)] }
        return [.string(text)]
    }

    /// Every value that a cell with this text can hold: the meanings, and binary data, which the grid shows as `0x00ff`.
    static func values(shownAs text: String) -> [MongoValue] {
        meanings(of: text) + (bytes(text.trimmingCharacters(in: .whitespacesAndNewlines)).map { data in
            binarySubtypes.map { MongoValue.binary(data, subtype: $0) }
        } ?? [])
    }

    /// The grid does not show the subtype, and data with another one is another value. These are the ones that
    /// https://bsonspec.org/spec.html names; from 128 on, each application has its own.
    private static let binarySubtypes: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 128]

    private static func bytes(_ text: String) -> Data? {
        let digits = Array(text.utf8.dropFirst(2))
        guard text.hasPrefix("0x"), digits.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = Character(UnicodeScalar(digits[index])).hexDigitValue, let low = Character(UnicodeScalar(digits[index + 1])).hexDigitValue else { return nil }
            data.append(UInt8(high << 4 | low))
        }
        return data
    }

    /// True when the first two meanings are a number and the double nearest to it, as for 1.10. With 1.5 they are equal.
    static func isRounded(_ meanings: [MongoValue]) -> Bool {
        guard meanings.count > 1, case .double(let double) = meanings[0], case .decimal128(let decimal) = meanings[1] else { return false }
        return !decimal.isEqual(to: double)
    }

    /// A cell value for a field.
    /// - Parameter type: The type that the field had, as the grid names it. Anything else than one type gives the natural conversion.
    static func value(_ value: DBValue, type: String?, field: String) throws(DBError) -> MongoValue {
        switch value {
        case .null: return .null
        case .bool(let flag): return .bool(flag)
        case .int(let number): return integer(number, type: type)
        case .uint(let number):
            if let number = Int64(exactly: number) { return integer(number, type: type) }
            return try decimal(String(number), field)
        case .double(let number): return type == "decimal" ? try decimal(number.description, field) : .double(number)
        case .decimal(let text): return try type == "double" ? parsed(text, as: "double", field) : decimal(text, field)
        case .bytes(let data): return .binary(data, subtype: 0)
        case .temporal(let text): return try parsed(text, as: "date", field)
        case .json(let text):
            do { return try MongoValue(extendedJSON: text) } catch { throw invalid(text, "Extended JSON", field) }
        case .text(let text): return try parsed(text, as: type ?? "string", field)
        }
    }

    private static func parsed(_ text: String, as type: String, _ field: String) throws(DBError) -> MongoValue {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: MongoValue?
        switch type {
        case "int", "long": value = Int64(trimmed).map { integer($0, type: type) }
        case "double": value = Double(trimmed).map(MongoValue.double)
        case "decimal": return try decimal(trimmed, field)
        case "bool": value = Bool(trimmed.lowercased()).map(MongoValue.bool)
        case "date": value = date(trimmed)
        case "objectId": value = MongoObjectID(hex: trimmed).map(MongoValue.objectID)
        case "uuid": value = uuid(trimmed)
        case "object", "array": value = (try? MongoValue(extendedJSON: trimmed)).flatMap { $0.typeName == type ? $0 : nil }
        default: return .string(text)
        }
        guard let value else { throw invalid(text, type, field) }
        return value
    }

    private static func integer(_ number: Int64, type: String?) -> MongoValue {
        switch type {
        case "long": .int64(number)
        case "double": .double(Double(number))
        case "decimal": MongoDecimal128(String(number)).map(MongoValue.decimal128) ?? .int64(number)
        default: Int32(exactly: number).map(MongoValue.int32) ?? .int64(number)
        }
    }

    private static func decimal(_ text: String, _ field: String) throws(DBError) -> MongoValue {
        guard let number = MongoDecimal128(text) else { throw invalid(text, "decimal", field) }
        return .decimal128(number)
    }

    private static func date(_ text: String) -> MongoValue? {
        guard text.utf8.count >= 10, let value = try? MongoValue(extendedJSON: "ISODate(\(MongoshText.quoted(text)))") else { return nil }
        return value
    }

    private static func uuid(_ text: String) -> MongoValue? {
        guard let id = UUID(uuidString: text) else { return nil }
        return .binary(withUnsafeBytes(of: id.uuid) { Data($0) }, subtype: 4)
    }

    private static func invalid(_ text: String, _ type: String, _ field: String) -> DBError {
        .syntax(message: "“\(text.prefix(60))” is not a valid \(type) for “\(field)”.", position: nil)
    }
}

private extension MongoDecimal128 {
    /// Exact, unlike a conversion to `Double`. It may say no for equal numbers near the smallest decimal.
    func isEqual(to number: Double) -> Bool {
        guard number.isFinite else { return true }
        if number == 0 { return !description.contains { ("1"..."9").contains($0) } }
        // A finite double has at most 767 digits. The ones with more than 34 are not a decimal, so this gives nil.
        guard let exact = MongoDecimal128(String(format: "%.766e", number)) else { return false }
        return exact.withAllDigits == withAllDigits
    }

    /// 1.5, 1.50 and 15E-1 have different bits. With zeros up to the 34 digits, equal numbers have the same ones.
    private var withAllDigits: MongoDecimal128? {
        let parts = description.split(separator: "E")
        let zeros = String(repeating: "0", count: 34)
        return MongoDecimal128(parts[0] + (parts[0].contains(".") ? "" : ".") + zeros + (parts.count > 1 ? "E" + parts[1] : ""))
    }
}
