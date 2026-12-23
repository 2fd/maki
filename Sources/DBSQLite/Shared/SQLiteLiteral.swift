import DBCore
import Foundation

/// Values as they are written in an SQL file: SQLite reads back the same value with the same storage class, whatever the column says.
public enum SQLiteLiteral {
    public static func text(_ value: DBValue) -> String {
        switch value {
        case .null: "NULL"
        case .bool(let flag): flag ? "1" : "0"
        case .int(let number): String(number)
        case .uint(let number): String(number)
        case .double(let number): text(number)
        // These do not come from SQLite. As text, nothing of them is lost.
        case .decimal(let text), .temporal(let text), .json(let text), .text(let text): self.text(text)
        case .bytes(let data): "X'\(hexadecimal(data))'"
        }
    }

    public static func text(_ text: String) -> String {
        // SQLite stops reading a statement at a zero byte.
        guard !text.utf8.contains(0) else { return self.text(encoded: Data(text.utf8)) }
        guard text.utf8.contains(UInt8(ascii: "'")) else { return "'\(text)'" }
        var bytes = [UInt8(ascii: "'")]
        for byte in text.utf8 {
            if byte == UInt8(ascii: "'") { bytes.append(byte) }
            bytes.append(byte)
        }
        bytes.append(UInt8(ascii: "'"))
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A value of the class `TEXT` with exactly these bytes, also if they are not UTF-8.
    public static func text(encoded bytes: Data) -> String { "CAST(X'\(hexadecimal(bytes))' AS TEXT)" }

    /// The shortest text that gives the same number. SQLite has no word for infinity, and stores NaN as `NULL`.
    public static func text(_ number: Double) -> String {
        if number.isNaN { return "NULL" }
        if number.isInfinite { return number < 0 ? "-9.0e+999" : "9.0e+999" }
        return number.description
    }

    /// An expression that gives the literal of a column as text, for the transports that do not keep the storage class of a value or that
    /// round large integers.
    /// - Parameters:
    ///   - column: Quoted.
    ///   - keepsBytes: Every text comes as its bytes. JSON cannot carry one that is not UTF-8, and puts U+FFFD in the place of what is wrong.
    public static func expression(of column: String, keepsBytes: Bool = false) -> String {
        // `quote` cuts a text at its first zero.
        let condition = keepsBytes ? "" : " AND instr(CAST(\(column) AS BLOB), X'00') > 0"
        return "CASE WHEN typeof(\(column)) = 'text'\(condition) THEN 'CAST(X''' || hex(\(column)) || ''' AS TEXT)' ELSE quote(\(column)) END"
    }

    private static func hexadecimal(_ data: Data) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(data.count * 2)
        for byte in data { output.append(digits[Int(byte >> 4)]); output.append(digits[Int(byte & 15)]) }
        return String(decoding: output, as: UTF8.self)
    }
}
