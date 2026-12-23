import DBCore
import Foundation

/// How the text that the server printed becomes a `DBValue`. Whatever does not have the expected form stays as text, and every
/// number keeps the digits that the server wrote.
enum ValueReading: Sendable, Hashable {
    case text, boolean, integer, number, binary, temporal, json

    func value(from bytes: ArraySlice<UInt8>) -> DBValue {
        switch self {
        case .boolean where bytes.elementsEqual([UInt8(ascii: "t")]): return .bool(true)
        case .boolean where bytes.elementsEqual([UInt8(ascii: "f")]): return .bool(false)
        case .integer:
            if let number = Self.integer(bytes) { return .int(number) }
        case .binary:
            if let data = Self.hexadecimal(bytes) ?? Self.escaped(bytes) { return .bytes(data) }
        default: break
        }
        // A database with the encoding SQL_ASCII can hold text that is not UTF-8.
        guard let text = String(validating: bytes, as: UTF8.self) else { return .bytes(Data(bytes)) }
        return switch self {
        case .number: .decimal(text)
        case .temporal: .temporal(text)
        case .json: .json(text)
        case .text, .boolean, .integer, .binary: .text(text)
        }
    }

    private static func integer(_ bytes: ArraySlice<UInt8>) -> Int64? {
        let isNegative = bytes.first == UInt8(ascii: "-")
        let digits = isNegative ? bytes.dropFirst() : bytes
        guard !digits.isEmpty else { return nil }
        var result: Int64 = 0
        for byte in digits {
            guard case let digit = Int64(byte) - 48, (0...9).contains(digit) else { return nil }
            let (shifted, overflowed) = result.multipliedReportingOverflow(by: 10)
            // Built as a negative number, because the lowest Int64 has no positive counterpart.
            let (next, passed) = shifted.subtractingReportingOverflow(digit)
            guard !overflowed, !passed else { return nil }
            result = next
        }
        if isNegative { return result }
        return result == .min ? nil : -result
    }

    /// `\x1f8b`, the default form of `bytea`.
    private static func hexadecimal(_ bytes: ArraySlice<UInt8>) -> Data? {
        let digits = bytes.dropFirst(2)
        guard bytes.starts(with: [UInt8(ascii: "\\"), UInt8(ascii: "x")]), digits.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: digits.count / 2)
        var high: UInt8?
        for byte in digits {
            guard let value = hexadecimalDigit(byte) else { return nil }
            if let first = high {
                data.append(first << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        return data
    }

    private static func hexadecimalDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    /// `a\\b\000`, the form of `bytea` when `bytea_output` is `escape`.
    private static func escaped(_ bytes: ArraySlice<UInt8>) -> Data? {
        var data = Data(capacity: bytes.count)
        var rest = bytes
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "\\") else { data.append(byte); continue }
            if rest.first == UInt8(ascii: "\\") {
                data.append(byte)
                rest = rest.dropFirst()
            } else {
                let digits = rest.prefix(3)
                guard digits.count == 3, digits.allSatisfy({ (0x30...0x37).contains($0) }) else { return nil }
                let value = digits.reduce(0) { $0 << 3 | Int($1 - 0x30) }
                guard value <= 0xFF else { return nil }
                data.append(UInt8(value))
                rest = rest.dropFirst(3)
            }
        }
        return data
    }
}
