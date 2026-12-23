import Foundation

/// Any BSON value. Cases keep the exact BSON type, so a document survives a round trip through text (DOC-3).
public enum MongoValue: Sendable, Hashable {
    case double(Double)
    case string(String)
    case document(MongoDocument)
    case array([MongoValue])
    case binary(Data, subtype: UInt8)
    case objectID(MongoObjectID)
    case bool(Bool)
    /// Milliseconds since 1970-01-01T00:00:00Z.
    case date(milliseconds: Int64)
    case null
    case regex(pattern: String, options: String)
    case javascript(String)
    case javascriptWithScope(String, scope: MongoDocument)
    case int32(Int32)
    /// Internal replication timestamp, not a date.
    case timestamp(seconds: UInt32, increment: UInt32)
    case int64(Int64)
    case decimal128(MongoDecimal128)
    case minKey
    case maxKey
    // Deprecated types: servers may still return them.
    case undefined
    case dbPointer(namespace: String, id: MongoObjectID)
    case symbol(String)
}

extension MongoValue {
    public var documentValue: MongoDocument? { if case .document(let value) = self { value } else { nil } }
    public var arrayValue: [MongoValue]? { if case .array(let value) = self { value } else { nil } }
    public var stringValue: String? { if case .string(let value) = self { value } else { nil } }

    /// Any numeric type that holds a whole number.
    public var integerValue: Int64? {
        switch self {
        case .int32(let value): Int64(value)
        case .int64(let value): value
        case .double(let value): Int64(exactly: value)
        default: nil
        }
    }

    /// Name used by `$type` and by drivers, e.g. `objectId`.
    public var typeName: String {
        switch self {
        case .double: "double"
        case .string: "string"
        case .document: "object"
        case .array: "array"
        case .binary: "binData"
        case .objectID: "objectId"
        case .bool: "bool"
        case .date: "date"
        case .null: "null"
        case .regex: "regex"
        case .javascript: "javascript"
        case .javascriptWithScope: "javascriptWithScope"
        case .int32: "int"
        case .timestamp: "timestamp"
        case .int64: "long"
        case .decimal128: "decimal"
        case .minKey: "minKey"
        case .maxKey: "maxKey"
        case .undefined: "undefined"
        case .dbPointer: "dbPointer"
        case .symbol: "symbol"
        }
    }
}

extension MongoValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int32) { self = .int32(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: MongoValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, MongoValue)...) {
        self = .document(MongoDocument(elements.map { MongoDocument.Field(key: $0.0, value: $0.1) }))
    }
}

/// Fields in order. Keys may repeat when they come from a server; text parsers reject that.
public struct MongoDocument: Sendable, Hashable, RandomAccessCollection, ExpressibleByDictionaryLiteral {
    public struct Field: Sendable, Hashable {
        public var key: String
        public var value: MongoValue
        public init(key: String, value: MongoValue) { self.key = key; self.value = value }
    }

    public private(set) var fields: [Field]

    public init(_ fields: [Field] = []) { self.fields = fields }
    public init(dictionaryLiteral elements: (String, MongoValue)...) {
        fields = elements.map { Field(key: $0.0, value: $0.1) }
    }

    public var startIndex: Int { fields.startIndex }
    public var endIndex: Int { fields.endIndex }
    public subscript(position: Int) -> Field { fields[position] }

    /// Reads the first field with this key. Writing replaces it in place, appends it, or with `nil` removes it.
    public subscript(key: String) -> MongoValue? {
        get { index(of: key).map { fields[$0].value } }
        set {
            switch (index(of: key), newValue) {
            case (let index?, let value?): fields[index].value = value
            case (let index?, nil): fields.remove(at: index)
            case (nil, let value?): fields.append(Field(key: key, value: value))
            case (nil, nil): break
            }
        }
    }

    public mutating func append(_ key: String, _ value: MongoValue) { fields.append(Field(key: key, value: value)) }

    /// Compares bytes: BSON keys that differ only in Unicode normalization are different keys.
    private func index(of key: String) -> Int? { fields.firstIndex { $0.key.utf8.elementsEqual(key.utf8) } }
}

public struct MongoObjectID: Sendable, Hashable, CustomStringConvertible {
    /// Always 12 bytes.
    public let bytes: Data

    public init?(bytes: Data) {
        guard bytes.count == 12 else { return nil }
        self.bytes = Data(bytes)
    }

    private init(uncheckedBytes: Data) { bytes = uncheckedBytes }

    /// 24 hexadecimal digits.
    public init?(hex: String) {
        let digits = Array(hex.utf16)
        guard digits.count == 24 else { return nil }
        var bytes = Data(capacity: 12)
        for index in stride(from: 0, to: 24, by: 2) {
            guard let high = digits[index].hexValue, let low = digits[index + 1].hexValue else { return nil }
            bytes.append(UInt8(high << 4 | low))
        }
        self.bytes = bytes
    }

    /// A new unique identifier. It starts with the time, so identifiers sort by creation.
    public static func generate(at date: Date = Date()) -> MongoObjectID {
        let seconds = UInt32(exactly: date.timeIntervalSince1970.rounded(.down)) ?? 0
        var bytes = withUnsafeBytes(of: seconds.bigEndian) { Data($0) }
        for _ in 0..<8 { bytes.append(UInt8.random(in: .min ... .max)) }
        return MongoObjectID(uncheckedBytes: bytes)
    }

    public var description: String { bytes.map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined() }
}
