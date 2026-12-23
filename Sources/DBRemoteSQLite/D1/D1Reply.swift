import DBCore
import Foundation

struct D1Failure: Sendable, Hashable {
    var code: Int?
    var message = ""
}

/// An answer of the API of Cloudflare: `{"success": true, "errors": [], "messages": [], "result": …}`.
struct D1Reply<Value> {
    var isSuccess = false
    var errors: [D1Failure] = []
    /// `nil` if it is not there, or if it is `null`.
    var result: Value?

    init(_ data: Data, result read: (inout JSONReader) throws -> Value) throws {
        var reader = JSONReader(data)
        try reader.object { reader, key in
            switch key {
            case "success": isSuccess = try reader.optionalFlag() ?? false
            case "errors": errors = try Self.failures(&reader)
            case "result": if try reader.kind() == .null { try reader.skip() } else { result = try read(&reader) }
            default: try reader.skip()
            }
        }
        try reader.end()
    }

    private static func failures(_ reader: inout JSONReader) throws -> [D1Failure] {
        guard try reader.kind() == .array else {
            try reader.skip()
            return []
        }
        var failures: [D1Failure] = []
        try reader.array { reader in
            guard try reader.kind() == .object else { return try reader.skip() }
            var failure = D1Failure()
            try reader.object { reader, key in
                switch key {
                case "code": failure.code = try reader.optionalInteger().flatMap { Int(exactly: $0) }
                case "message": failure.message = try reader.optionalString() ?? ""
                default: try reader.skip()
                }
            }
            failures.append(failure)
        }
        return failures
    }
}

/// What `/raw` says about one statement. Its rows are lists, so two columns with the same name are two columns.
struct D1Result: Sendable {
    var columns: [String] = []
    var rows: [ResultRow] = []
    /// There were more rows than the limit.
    var isTruncated = false
    var isSuccess = true
    var error: String?
    var changedDatabase = false
    /// Close to the real one, D1 says.
    var changes: Int?
    var rowsRead: Int?
    var rowsWritten: Int?
    /// Columns with a number that D1 may have rounded.
    var roundedColumns: Set<Int> = []

    static func list(_ reader: inout JSONReader, rowLimit: Int?) throws -> [D1Result] {
        var results: [D1Result] = []
        try reader.array { results.append(try D1Result(&$0, rowLimit: rowLimit)) }
        return results
    }

    private init(_ reader: inout JSONReader, rowLimit: Int?) throws {
        try reader.object { reader, key in
            switch key {
            case "results": try readRows(&reader, rowLimit)
            case "success": isSuccess = try reader.optionalFlag() ?? false
            case "error": error = try reader.optionalString()
            case "meta": try readMeta(&reader)
            default: try reader.skip()
            }
        }
    }

    private mutating func readRows(_ reader: inout JSONReader, _ rowLimit: Int?) throws {
        guard try reader.kind() == .object else { return try reader.skip() }
        try reader.object { reader, key in
            switch key {
            case "columns": try reader.array { columns.append(try $0.optionalString() ?? "") }
            case "rows":
                try reader.array { reader in
                    if let rowLimit, rows.count >= rowLimit {
                        isTruncated = true
                        return try reader.skip()
                    }
                    var row: ResultRow = []
                    row.reserveCapacity(columns.count)
                    try reader.array { row.append(try value(&$0, column: row.count)) }
                    rows.append(row)
                }
            default: try reader.skip()
            }
        }
        // The app takes for granted that every row has all of them.
        guard rows.allSatisfy({ $0.count == columns.count }) else { throw JSONReader.Malformed() }
    }

    private mutating func readMeta(_ reader: inout JSONReader) throws {
        guard try reader.kind() == .object else { return try reader.skip() }
        func amount(_ reader: inout JSONReader) throws -> Int? { try reader.optionalInteger().flatMap { Int(exactly: $0) }.map { max(0, $0) } }
        try reader.object { reader, key in
            switch key {
            case "changed_db": changedDatabase = try reader.optionalFlag() ?? false
            case "changes": changes = try amount(&reader)
            case "rows_read": rowsRead = try amount(&reader)
            case "rows_written": rowsWritten = try amount(&reader)
            default: try reader.skip()
            }
        }
    }

    // MARK: Values

    /// The API gives the numbers of JavaScript: from here on, two whole numbers can arrive as the same one (D1-3).
    private static let firstRounded = 0x1p53
    /// No whole number of SQLite is larger, not even rounded.
    private static let lastWhole = 0x1p63
    static let approximately = "≈"

    private mutating func value(_ reader: inout JSONReader, column: Int) throws -> DBValue {
        switch try reader.kind() {
        case .null:
            try reader.skip()
            return .null
        case .flag: return .bool(try reader.flag())
        case .string: return .text(try reader.string())
        case .array: return .bytes(try reader.byteList())
        case .object: throw JSONReader.Malformed()
        case .number:
            let text = try reader.number()
            guard let number = Double(text) else { throw JSONReader.Malformed() }
            guard !text.contains(where: { ".eE".contains($0) }), number.magnitude <= Self.lastWhole else { return .double(number) }
            guard number.magnitude >= Self.firstRounded else { return .int(Int64(number)) }
            roundedColumns.insert(column)
            // Not a number, so nobody can take it for the exact one.
            return .decimal(Self.approximately + text)
        }
    }
}
