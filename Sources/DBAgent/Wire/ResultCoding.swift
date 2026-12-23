import DBCore
import Foundation

/// A value is `null` or a string: one letter for the type and then the exact text. No JSON number is used, because many readers
/// turn them into doubles.
///
///     b1 b0   bool          n1.10   decimal       c2024-01-31   temporal
///     i-5     int           tHello  text          j{"a":1}      json
///     u5      uint          xAP8=   bytes, in base64
///     d0.1    double: shortest text that reads back the same, also `inf`, `-inf` and `nan`
enum WireValue {
    static func encode(_ value: DBValue) -> String? {
        switch value {
        case .null: nil
        case .bool(let flag): flag ? "b1" : "b0"
        case .int(let number): "i\(number)"
        case .uint(let number): "u\(number)"
        case .double(let number): "d\(number)"
        case .decimal(let text): "n" + text
        case .text(let text): "t" + text
        case .bytes(let data): "x" + data.base64EncodedString()
        case .temporal(let text): "c" + text
        case .json(let text): "j" + text
        }
    }

    /// `nil` when the text is not a value of this protocol.
    static func decode(_ encoded: String?) -> DBValue? {
        guard let encoded else { return .null }
        // Bytes: a combining mark after the letter would join it in one character.
        guard let type = encoded.utf8.first, type < 0x80 else { return nil }
        let text = String(Substring(encoded.utf8.dropFirst()))
        switch Unicode.Scalar(type) {
        case "b": return text == "1" ? .bool(true) : text == "0" ? .bool(false) : nil
        case "i": return Int64(text).map(DBValue.int)
        case "u": return UInt64(text).map(DBValue.uint)
        case "d": return Double(text).map(DBValue.double)
        case "n": return .decimal(text)
        case "t": return .text(text)
        case "x": return Data(base64Encoded: text).map(DBValue.bytes)
        case "c": return .temporal(text)
        case "j": return .json(text)
        default: return nil
        }
    }
}

struct WireResultSet: Codable {
    struct Column: Codable {
        var name: String
        var type: String
        var kind: String
    }

    var columns: [Column]
    var rows: [[String?]]
    var affectedRows: Int?
    var rowsRead: Int?
    var commandTag: String?
    var seconds: Double
    var isTruncated: Bool
    var notices: [String]
    var documents: [String]?

    init(_ result: ResultSet) {
        columns = result.columns.map { Column(name: $0.name, type: $0.typeName, kind: $0.kind.rawValue) }
        rows = result.rows.map { $0.map(WireValue.encode) }
        affectedRows = result.affectedRows
        rowsRead = result.rowsRead
        commandTag = result.commandTag
        seconds = result.duration / .seconds(1)
        isTruncated = result.isTruncated
        notices = result.notices
        documents = result.documents
    }

    func result() throws -> ResultSet {
        let values = try rows.map { row in
            try row.map { encoded in
                guard let value = WireValue.decode(encoded) else { throw AgentError(.malformedRequest, "The reply has a value that is not valid.") }
                return value
            }
        }
        return ResultSet(columns: columns.map { ResultColumn(name: $0.name, typeName: $0.type, kind: ValueKind(rawValue: $0.kind) ?? .other) },
                         rows: values, affectedRows: affectedRows, commandTag: commandTag, duration: Duration(wireSeconds: seconds) ?? .zero,
                         isTruncated: isTruncated, notices: notices, documents: documents, rowsRead: rowsRead)
    }
}

extension Duration {
    /// `nil` unless it is between zero and a year. `Duration.seconds` stops the process with numbers that do not fit.
    init?(wireSeconds seconds: Double) {
        guard (0...31_536_000).contains(seconds) else { return nil }
        self = .seconds(seconds)
    }
}

/// Upper bounds of what each part takes once encoded, to cut a result without encoding it twice.
enum WireSize {
    static func of(_ text: String) -> Int {
        // Quotes and the comma that follows.
        text.utf8.reduce(into: 3) { size, byte in
            size += byte < 0x20 || byte == 0x7F ? 6 : byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") ? 2 : 1
        }
    }

    static func of(_ value: DBValue) -> Int {
        switch value {
        case .null: 5
        case .bool: 5
        case .int, .uint, .double: 32
        case .bytes(let data): (data.count / 3 + 1) * 4 + 4
        case .decimal(let text), .text(let text), .temporal(let text), .json(let text): of(text) + 1
        }
    }

    static func of(_ row: ResultRow, document: String?) -> Int { row.reduce(3) { $0 + of($1) } + (document.map(of) ?? 0) }

    /// Everything but the rows.
    static func ofHeader(_ result: ResultSet) -> Int {
        let columns = result.columns.reduce(0) { $0 + of($1.name) + of($1.typeName) + 64 }
        return result.notices.reduce(columns + 256) { $0 + of($1) } + (result.commandTag.map(of) ?? 0)
    }
}
