import Foundation

struct InvalidMongoValue: Error { var message: String }

/// The functions that build BSON values in a query. They take literals only.
enum MongoConstructor: String, CaseIterable {
    case objectID = "ObjectId", isoDate = "ISODate", date = "Date"
    case numberInt = "NumberInt", int32 = "Int32", numberLong = "NumberLong", long = "Long"
    case numberDecimal = "NumberDecimal", decimal128 = "Decimal128", double = "Double"
    case uuid = "UUID", binData = "BinData", timestamp = "Timestamp", minKey = "MinKey", maxKey = "MaxKey"

    func value(_ arguments: [MongoValue]) throws(InvalidMongoValue) -> MongoValue {
        switch (self, arguments.count) {
        case (.objectID, 0): return .objectID(.generate())
        case (.objectID, 1):
            guard let id = arguments[0].stringValue.flatMap(MongoObjectID.init(hex:)) else {
                throw InvalidMongoValue(message: "An ObjectId has 24 hexadecimal digits.")
            }
            return .objectID(id)
        case (.isoDate, 0), (.date, 0):
            return .date(milliseconds: Int64(Date().timeIntervalSince1970 * 1000))
        case (.isoDate, 1), (.date, 1):
            if self == .date, let milliseconds = arguments[0].integerValue { return .date(milliseconds: milliseconds) }
            guard let date = arguments[0].stringValue.flatMap(MongoDate.parse) else {
                throw InvalidMongoValue(message: "Expected a date such as \"2024-05-01T10:20:30Z\".")
            }
            guard date.isUnambiguous || self == .isoDate else {
                throw InvalidMongoValue(message: "Add a time zone to the date, for example Z.")
            }
            return .date(milliseconds: date.milliseconds)
        case (.numberInt, 1), (.int32, 1):
            guard let number = Self.integer(arguments[0]).flatMap(Int32.init(exactly:)) else {
                throw InvalidMongoValue(message: "Expected a 32-bit whole number.")
            }
            return .int32(number)
        case (.numberLong, 1), (.long, 1):
            guard let number = Self.integer(arguments[0]) else { throw InvalidMongoValue(message: "Expected a 64-bit whole number.") }
            return .int64(number)
        case (.numberDecimal, 1), (.decimal128, 1):
            let text: String? = switch arguments[0] {
            case .string(let text): text
            case .double(let number): number.description
            default: arguments[0].integerValue.map(String.init)
            }
            guard let number = text.flatMap(MongoDecimal128.init) else {
                throw InvalidMongoValue(message: "Expected a decimal number of at most 34 digits.")
            }
            return .decimal128(number)
        case (.double, 1):
            switch arguments[0] {
            case .double: return arguments[0]
            case .int32(let number): return .double(Double(number))
            case .int64(let number): return .double(Double(number))
            case .string(let text):
                if let number = ExtendedJSONReader.double(text) { return .double(number) }
            default: break
            }
            throw InvalidMongoValue(message: "Expected a number.")
        case (.uuid, 0): return .binary(Self.bytes(of: UUID()), subtype: 4)
        case (.uuid, 1):
            guard let uuid = arguments[0].stringValue.flatMap(UUID.init(uuidString:)) else {
                throw InvalidMongoValue(message: "Expected a UUID such as \"6ba7b810-9dad-11d1-80b4-00c04fd430c8\".")
            }
            return .binary(Self.bytes(of: uuid), subtype: 4)
        case (.binData, 2):
            guard let subtype = arguments[0].integerValue.flatMap(UInt8.init(exactly:)),
                  let data = arguments[1].stringValue.flatMap({ Data(base64Encoded: $0) }) else {
                throw InvalidMongoValue(message: "Expected BinData(subtype, \"base64\").")
            }
            return .binary(data, subtype: subtype)
        case (.timestamp, 1), (.timestamp, 2):
            let parts = arguments[0].documentValue.map { [$0["t"], $0["i"]] } ?? arguments
            guard parts.count == 2, let seconds = parts[0]?.integerValue.flatMap(UInt32.init(exactly:)),
                  let increment = parts[1]?.integerValue.flatMap(UInt32.init(exactly:)) else {
                throw InvalidMongoValue(message: "Expected Timestamp(seconds, increment).")
            }
            return .timestamp(seconds: seconds, increment: increment)
        case (.minKey, 0): return .minKey
        case (.maxKey, 0): return .maxKey
        default: throw InvalidMongoValue(message: "Wrong number of arguments for \(rawValue).")
        }
    }

    static func bytes(of uuid: UUID) -> Data { withUnsafeBytes(of: uuid.uuid) { Data($0) } }

    private static func integer(_ value: MongoValue) -> Int64? { value.stringValue.flatMap { Int64($0) } ?? value.integerValue }
}

/// Turns the `{"$type": …}` wrappers of Extended JSON v2 (and the older `$binary`/`$type` pair) into values.
enum ExtendedJSONReader {
    /// `$regex`, `$options`, `$ref` and `$type` are not here: they are also query operators and DBRef fields.
    private static let wrappers: Set<String> = [
        "$oid", "$symbol", "$numberInt", "$numberLong", "$numberDouble", "$numberDecimal", "$binary", "$uuid", "$code",
        "$timestamp", "$regularExpression", "$dbPointer", "$date", "$minKey", "$maxKey", "$undefined",
    ]

    /// The document itself when it wraps no type.
    /// - Parameter failure: builds the error for a wrapper with a wrong shape.
    static func value(from document: MongoDocument, failure: (String) -> any Error) throws -> MongoValue {
        guard let key = document.first(where: { $0.key.utf8.first == 0x24 && wrappers.contains($0.key) })?.key else { return .document(document) }
        guard let value = document[key].flatMap({ typed(key, $0, in: document) }) else {
            throw failure("Invalid \(key) value.")
        }
        return value
    }

    static func double(_ text: String) -> Double? {
        switch text {
        case "NaN": .nan
        case "Infinity": .infinity
        case "-Infinity": -.infinity
        default: text.utf8.allSatisfy { (0x30...0x39).contains($0) || [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains($0) } ? Double(text) : nil
        }
    }

    private static func typed(_ key: String, _ value: MongoValue, in document: MongoDocument) -> MongoValue? {
        if document.count == 2 {
            switch key {
            case "$code":
                guard let code = value.stringValue, let scope = document["$scope"]?.documentValue else { return nil }
                return .javascriptWithScope(code, scope: scope)
            case "$binary":
                guard let text = value.stringValue, let type = document["$type"]?.stringValue else { return nil }
                return binary(base64: text, subtype: type)
            default: return nil
            }
        }
        guard document.count == 1 else { return nil }
        let text = value.stringValue
        switch key {
        case "$oid": return text.flatMap(MongoObjectID.init(hex:)).map(MongoValue.objectID)
        case "$symbol": return text.map(MongoValue.symbol)
        case "$code": return text.map(MongoValue.javascript)
        case "$numberInt": return text.flatMap { Int32($0) }.map(MongoValue.int32)
        case "$numberLong": return text.flatMap { Int64($0) }.map(MongoValue.int64)
        case "$numberDouble": return text.flatMap(double).map(MongoValue.double)
        case "$numberDecimal": return text.flatMap(MongoDecimal128.init).map(MongoValue.decimal128)
        case "$uuid": return text.flatMap(UUID.init(uuidString:)).map { .binary(MongoConstructor.bytes(of: $0), subtype: 4) }
        case "$minKey": return value.integerValue == 1 ? .minKey : nil
        case "$maxKey": return value.integerValue == 1 ? .maxKey : nil
        case "$undefined": return value == .bool(true) ? .undefined : nil
        case "$date":
            if let text { return MongoDate.parse(text).flatMap { $0.isUnambiguous ? .date(milliseconds: $0.milliseconds) : nil } }
            return value.integerValue.map { .date(milliseconds: $0) }
        case "$binary":
            guard let parts = value.documentValue, parts.count == 2, let text = parts["base64"]?.stringValue,
                  let type = parts["subType"]?.stringValue else { return nil }
            return binary(base64: text, subtype: type)
        case "$timestamp":
            guard let parts = value.documentValue, parts.count == 2,
                  let seconds = parts["t"]?.integerValue.flatMap(UInt32.init(exactly:)),
                  let increment = parts["i"]?.integerValue.flatMap(UInt32.init(exactly:)) else { return nil }
            return .timestamp(seconds: seconds, increment: increment)
        case "$regularExpression":
            guard let parts = value.documentValue, parts.count == 2, let pattern = parts["pattern"]?.stringValue,
                  let options = parts["options"]?.stringValue else { return nil }
            return .regex(pattern, validatingOptions: options)
        case "$dbPointer":
            guard let parts = value.documentValue, parts.count == 2, let namespace = parts["$ref"]?.stringValue,
                  case .objectID(let id) = parts["$id"] else { return nil }
            return .dbPointer(namespace: namespace, id: id)
        default: return nil
        }
    }

    private static func binary(base64: String, subtype: String) -> MongoValue? {
        guard subtype.utf8.count <= 2, let type = UInt8(subtype, radix: 16), let data = Data(base64Encoded: base64) else { return nil }
        return .binary(data, subtype: type)
    }
}
