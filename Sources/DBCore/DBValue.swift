import Foundation

/// A single value as it came from the server. Lossless: numbers that do not fit a native type stay as text.
public enum DBValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    /// Arbitrary precision number, exactly as the server printed it.
    case decimal(String)
    case text(String)
    case bytes(Data)
    /// Date, time or timestamp, exactly as the server printed it.
    case temporal(String)
    /// JSON text (`json`, `jsonb`) or relaxed Extended JSON for MongoDB sub-documents and arrays.
    case json(String)

    public var isNull: Bool { self == .null }

    /// Text shown in a cell and written by exporters. `nil` for NULL.
    public var displayText: String? {
        switch self {
        case .null: nil
        case .bool(let value): value ? "true" : "false"
        case .int(let value): String(value)
        case .uint(let value): String(value)
        case .double(let value): value.description
        case .decimal(let value), .text(let value), .temporal(let value), .json(let value): value
        case .bytes(let data): "0x" + data.hexString
        }
    }

    public var isNumeric: Bool {
        switch self {
        case .int, .uint, .double, .decimal: true
        default: false
        }
    }
}

/// Coarse type of a column, used for alignment, editors and filters.
public enum ValueKind: String, Sendable, Hashable, Codable {
    case text, integer, decimal, boolean, temporal, json, binary, uuid, enumeration, array, other

    public var isNumeric: Bool { self == .integer || self == .decimal }
}
