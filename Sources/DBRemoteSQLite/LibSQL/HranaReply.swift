import DBCore
import Foundation

/// Why the server did not run a statement.
struct HranaError: Error, Sendable, Hashable {
    var message = ""
    var code: String?

    init(message: String = "", code: String? = nil) { (self.message, self.code) = (message, code) }

    /// `LibSqlTxTimeout`, for the statement after the one that waited too long. The stream goes on, outside of any transaction.
    var saysThatTheTransactionIsLost: Bool { code == "TRANSACTION_TIMEOUT" }

    init(_ reader: inout JSONReader) throws {
        guard try reader.kind() == .object else {
            message = try reader.optionalString() ?? ""
            return
        }
        var extended: String?
        try reader.object { reader, key in
            switch key {
            case "message": message = try reader.optionalString() ?? ""
            case "code": code = try reader.optionalString()
            case "extended_code": extended = try reader.optionalString()
            default: try reader.skip()
            }
        }
        code = extended ?? code
    }
}

struct HranaColumn: Sendable, Hashable {
    var name = ""
    var declaredType: String?

    static func list(_ reader: inout JSONReader) throws -> [HranaColumn] {
        var columns: [HranaColumn] = []
        try reader.array { reader in
            var column = HranaColumn()
            try reader.object { reader, key in
                switch key {
                case "name": column.name = try reader.optionalString() ?? ""
                case "decltype": column.declaredType = try reader.optionalString()
                default: try reader.skip()
                }
            }
            columns.append(column)
        }
        return columns
    }
}

/// `{"type": "integer", "value": "42"}`
enum HranaValue {
    /// JSON has no infinity, so it comes without its value and without its sign.
    static let notFinite = DBValue.decimal("not finite")

    static func row(_ reader: inout JSONReader) throws -> ResultRow {
        var row: ResultRow = []
        try reader.array { row.append(try read(&$0)) }
        return row
    }

    private static func read(_ reader: inout JSONReader) throws -> DBValue {
        var type = "", text: String?, base64: String?
        try reader.object { reader, key in
            switch key {
            case "type": type = try reader.string()
            case "value":
                switch try reader.kind() {
                case .number: text = try reader.number()
                case .string: text = try reader.string()
                default: try reader.skip()
                }
            case "base64": base64 = try reader.string()
            default: try reader.skip()
            }
        }
        switch type {
        case "null": return .null
        case "integer":
            guard let number = text.flatMap({ Int64($0) }) else { throw JSONReader.Malformed() }
            return .int(number)
        case "float":
            guard let text else { return notFinite }
            guard let number = Double(text) else { throw JSONReader.Malformed() }
            return .double(number)
        case "text":
            guard let text else { throw JSONReader.Malformed() }
            return .text(text)
        case "blob":
            // The server leaves out the padding.
            guard let base64, let data = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)) else {
                throw JSONReader.Malformed()
            }
            return .bytes(data)
        default: throw JSONReader.Malformed()
        }
    }
}

/// The answer to one statement.
struct HranaResult: Sendable {
    var columns: [HranaColumn] = []
    var rows: [ResultRow] = []
    var affectedRows: Int?
    /// Only a pipeline says it.
    var rowsRead: Int?
    var isTruncated = false
}

/// The answer to one request of a pipeline. Each kind uses some of these.
struct HranaResponse: Sendable {
    var error: HranaError?
    var result = HranaResult()
    /// Of a group, by step. `nil` for the ones that did not run.
    var steps: [HranaResult?] = []
    var stepErrors: [HranaError?] = []
    var isReadOnly: Bool?
    var isAutocommit: Bool?

    fileprivate init(_ reader: inout JSONReader) throws {
        try reader.object { reader, key in
            switch key {
            case "error": error = try HranaError(&reader)
            case "response": try readAnswer(&reader)
            default: try reader.skip()
            }
        }
    }

    private mutating func readAnswer(_ reader: inout JSONReader) throws {
        try reader.object { reader, key in
            switch key {
            case "result" where try reader.kind() == .object: try readResult(&reader)
            case "is_autocommit": isAutocommit = try reader.optionalFlag()
            default: try reader.skip()
            }
        }
    }

    private mutating func readResult(_ reader: inout JSONReader) throws {
        var result = HranaResult()
        try reader.object { reader, key in
            switch key {
            case "is_readonly": isReadOnly = try reader.optionalFlag()
            case "step_results":
                try reader.array { reader in
                    guard try reader.kind() == .object else {
                        steps.append(nil)
                        return try reader.skip()
                    }
                    var step = HranaResult()
                    try reader.object { try step.take(&$0, $1) }
                    steps.append(step)
                }
            case "step_errors":
                try reader.array { reader in
                    if try reader.kind() == .object { stepErrors.append(try HranaError(&reader)) } else {
                        stepErrors.append(nil)
                        try reader.skip()
                    }
                }
            default: try result.take(&reader, key)
            }
        }
        self.result = result
    }
}

private extension HranaResult {
    mutating func take(_ reader: inout JSONReader, _ key: String) throws {
        func amount(_ reader: inout JSONReader) throws -> Int? { try reader.optionalInteger().flatMap { Int(exactly: $0) }.map { max(0, $0) } }
        switch key {
        case "cols": columns = try HranaColumn.list(&reader)
        case "rows": try reader.array { rows.append(try HranaValue.row(&$0)) }
        case "affected_row_count": affectedRows = try amount(&reader)
        case "rows_read": rowsRead = try amount(&reader)
        default: try reader.skip()
        }
    }
}

/// `{"baton": …, "base_url": …, "results": […]}`
struct HranaPipelineReply: Sendable {
    var baton: String?
    var baseURL: String?
    var responses: [HranaResponse] = []

    init(_ data: Data) throws {
        var reader = JSONReader(data)
        try reader.object { reader, key in
            switch key {
            case "baton": baton = try reader.optionalString()
            case "base_url": baseURL = try reader.optionalString()
            case "results": try reader.array { responses.append(try HranaResponse(&$0)) }
            default: try reader.skip()
            }
        }
        try reader.end()
    }
}

/// One line of a cursor.
enum HranaEntry: Sendable {
    /// The first line.
    case start(baton: String?, baseURL: String?)
    case begin(step: Int, columns: [HranaColumn])
    case row(ResultRow)
    case end(affectedRows: Int?)
    case failure(step: Int, HranaError)
    /// The whole cursor failed.
    case fatal(HranaError)
    /// Something that a newer server says.
    case other

    init(_ line: Data) throws {
        var reader = JSONReader(line), type: String?, step = 0, columns: [HranaColumn] = [], row: ResultRow = [], affected: Int?, error = HranaError(), baton: String?, baseURL: String?
        try reader.object { reader, key in
            switch key {
            case "type": type = try reader.optionalString()
            case "step": step = try reader.optionalInteger().flatMap { Int(exactly: $0) } ?? -1
            case "cols": columns = try HranaColumn.list(&reader)
            case "row": row = try HranaValue.row(&reader)
            case "affected_row_count": affected = try reader.optionalInteger().flatMap { Int(exactly: $0) }
            case "error": error = try HranaError(&reader)
            case "baton": baton = try reader.optionalString()
            case "base_url": baseURL = try reader.optionalString()
            default: try reader.skip()
            }
        }
        try reader.end()
        self = switch type {
        case nil: .start(baton: baton, baseURL: baseURL)
        case "step_begin": .begin(step: step, columns: columns)
        case "row": .row(row)
        case "step_end": .end(affectedRows: affected)
        case "step_error": .failure(step: step, error)
        case "error": .fatal(error)
        default: .other
        }
    }
}
