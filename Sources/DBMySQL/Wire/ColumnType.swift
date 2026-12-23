import DBCore
import Foundation

/// Turns the text form of each type into a `DBValue`. Numbers that lose something as a native type keep the text of the server.
struct ColumnType {
    let resultColumn: ResultColumn
    private let form: Form

    private enum Form { case integer, number, temporal, json, bits(Int), text, bytes }

    private enum Code {
        static let decimal: UInt8 = 0, tiny: UInt8 = 1, short: UInt8 = 2, long: UInt8 = 3, float: UInt8 = 4, double: UInt8 = 5, null: UInt8 = 6
        static let timestamp: UInt8 = 7, longLong: UInt8 = 8, int24: UInt8 = 9, date: UInt8 = 10, time: UInt8 = 11, dateTime: UInt8 = 12
        static let year: UInt8 = 13, newDate: UInt8 = 14, bit: UInt8 = 16, timestamp2: UInt8 = 17, dateTime2: UInt8 = 18, time2: UInt8 = 19
        static let vector: UInt8 = 242, json: UInt8 = 245, newDecimal: UInt8 = 246, enumeration: UInt8 = 247, set: UInt8 = 248
        static let blobs: ClosedRange<UInt8> = 249...252
        static let string: UInt8 = 254, geometry: UInt8 = 255
    }

    private enum Flag {
        static let unsigned: UInt16 = 1 << 5, zeroFill: UInt16 = 1 << 6, enumeration: UInt16 = 1 << 8, set: UInt16 = 1 << 11
    }

    private static let binaryCharacterSet: UInt16 = 63

    /// How a value goes in a statement that must store the same one again.
    enum LiteralForm: Sendable { case number, text, bytes }

    var literalForm: LiteralForm {
        switch form {
        case .integer, .number: .number
        case .temporal, .json, .text: .text
        case .bits, .bytes: .bytes
        }
    }

    init(_ column: ColumnDefinition) {
        let isUnsigned = column.flags & Flag.unsigned != 0
        let isBinary = column.characterSet == Self.binaryCharacterSet

        func integer(_ name: String) -> (String, ValueKind, Form) {
            // The leading zeros of ZEROFILL (and of YEAR, which has the flag) are part of the text.
            (name + (isUnsigned && name != "year" ? " unsigned" : ""), .integer, column.flags & Flag.zeroFill != 0 ? .number : .integer)
        }
        func temporal(_ name: String) -> (String, ValueKind, Form) {
            ((1...6).contains(column.decimals) ? "\(name)(\(column.decimals))" : name, .temporal, .temporal)
        }

        let (typeName, kind, form): (String, ValueKind, Form) = switch column.type {
        case Code.tiny: integer(column.length == 1 ? "tinyint(1)" : "tinyint")
        case Code.short: integer("smallint")
        case Code.int24: integer("mediumint")
        case Code.long: integer("int")
        case Code.longLong: integer("bigint")
        case Code.year: integer("year")
        case Code.float: ("float", .decimal, .number)
        case Code.double: ("double", .decimal, .number)
        case Code.decimal, Code.newDecimal: (Self.decimalName(column, isUnsigned: isUnsigned), .decimal, .number)
        case Code.date, Code.newDate: ("date", .temporal, .temporal)
        case Code.time, Code.time2: temporal("time")
        case Code.dateTime, Code.dateTime2: temporal("datetime")
        case Code.timestamp, Code.timestamp2: temporal("timestamp")
        case Code.null: ("null", .other, .text)
        case Code.json: ("json", .json, .json)
        case Code.bit: ("bit(\(column.length))", .other, .bits(Int(min(column.length, 64))))
        case Code.geometry: ("geometry", .binary, .bytes)
        case Code.vector: ("vector", .binary, .bytes)
        case Code.enumeration: ("enum", .enumeration, .text)
        case Code.set: ("set", .enumeration, .text)
        case _ where column.flags & Flag.enumeration != 0: ("enum", .enumeration, .text)
        case _ where column.flags & Flag.set != 0: ("set", .enumeration, .text)
        case Code.blobs: (Self.largeName(column.length, isBinary: isBinary), isBinary ? .binary : .text, isBinary ? .bytes : .text)
        case _ where isBinary: ("\(column.type == Code.string ? "binary" : "varbinary")(\(column.length))", .binary, .bytes)
        default: (Self.characterName(column), .text, .text)
        }
        resultColumn = ResultColumn(name: column.name, typeName: typeName, kind: kind)
        self.form = form
    }

    func value(_ bytes: Data) -> DBValue {
        switch form {
        case .bytes: return .bytes(bytes)
        case .bits(let count): return .text(Self.bitText(bytes, count: count))
        case .integer, .number, .temporal, .json, .text: break
        }
        // Text that is not valid in the character set stays as it came.
        guard let text = String(validating: bytes, as: UTF8.self) else { return .bytes(bytes) }
        switch form {
        case .integer: return Int64(text).map(DBValue.int) ?? UInt64(text).map(DBValue.uint) ?? .text(text)
        case .number: return .decimal(text)
        case .temporal: return .temporal(text)
        case .json: return .json(text)
        case .text, .bytes, .bits: return .text(text)
        }
    }

    /// BIT arrives as big-endian bytes, even in the text protocol.
    private static func bitText(_ bytes: Data, count: Int) -> String {
        let digits = bytes.suffix(8).map { byte in
            let text = String(byte, radix: 2)
            return String(repeating: "0", count: 8 - text.count) + text
        }.joined()
        return digits.count > count ? String(digits.suffix(count)) : digits
    }

    /// The length counts the digits, the point when there are decimals, and the sign unless it is unsigned.
    private static func decimalName(_ column: ColumnDefinition, isUnsigned: Bool) -> String {
        let extra = (column.decimals > 0 ? 1 : 0) + (isUnsigned ? 0 : 1)
        let precision = Int(column.length) - extra
        let size = (1...65).contains(precision) && column.decimals <= 38 ? "(\(precision),\(column.decimals))" : ""
        return "decimal\(size)\(isUnsigned ? " unsigned" : "")"
    }

    private static func characterName(_ column: ColumnDefinition) -> String {
        let name = column.type == Code.string ? "char" : "varchar"
        return bytesPerCharacter(column.characterSet).map { "\(name)(\(column.length / $0))" } ?? name
    }

    /// All TEXT and BLOB types share one code and differ in their length.
    private static func largeName(_ length: UInt32, isBinary: Bool) -> String {
        let unit: UInt32 = isBinary ? 1 : 4
        let prefix = length <= 0xFF * unit ? "tiny" : length <= 0xFFFF * unit ? "" : length <= 0xFF_FFFF * unit ? "medium" : "long"
        return prefix + (isBinary ? "blob" : "text")
    }

    /// Of the character sets that a session set to utf8mb4 gets; `nil` for the rest.
    private static func bytesPerCharacter(_ collation: UInt16) -> UInt32? {
        switch collation {
        case 45, 46, 224...247, 255...323, 2304...2559: 4
        case 33, 76, 83, 192...215, 223: 3
        default: nil
        }
    }
}
