import DBCore
import DBLanguage
import Foundation

/// Lays out replies as grids.
///
/// RESP2 sends maps as flat arrays and scores as text, so the command decides the shape. A reply that does not fit it, such as
/// `QUEUED`, falls back to a layout that only depends on the reply.
enum ReplyShape: Sendable, Hashable {
    case automatic
    /// Two columns, from a map, a flat array or an array of pairs.
    case pairs(String, String)
    /// Stream entries: `[id, fields]`.
    case entries
    /// Stream entries of several streams.
    case streams
    /// `[cursor, elements]`, one or two columns.
    case scan([String])
    case info

    init(_ command: RedisCommand) {
        func hasOption(_ name: String, from index: Int) -> Bool {
            command.arguments.indices.dropFirst(index).contains { command.keyword(at: $0) == name }
        }
        switch (command.name, command.keyword(at: 1)) {
        case ("HGETALL", _), ("HELLO", _), ("CONFIG", "GET"), ("MEMORY", "STATS"), ("XINFO", "STREAM"), ("ACL", "GETUSER"), ("PUBSUB", "NUMSUB"):
            self = .pairs("field", "value")
        case ("HRANDFIELD", _) where hasOption("WITHVALUES", from: 3): self = .pairs("field", "value")
        case ("ZPOPMIN", _), ("ZPOPMAX", _): self = .pairs("member", "score")
        case ("ZRANDMEMBER", _) where hasOption("WITHSCORES", from: 3): self = .pairs("member", "score")
        case ("ZRANGE", _), ("ZREVRANGE", _), ("ZRANGEBYSCORE", _), ("ZREVRANGEBYSCORE", _):
            self = hasOption("WITHSCORES", from: 4) ? .pairs("member", "score") : .automatic
        case ("ZDIFF", let count?), ("ZINTER", let count?), ("ZUNION", let count?):
            let firstOption = min(max(0, Int(count) ?? 0), command.arguments.count) + 2
            self = hasOption("WITHSCORES", from: firstOption) ? .pairs("member", "score") : .automatic
        case ("XRANGE", _), ("XREVRANGE", _): self = .entries
        case ("XREAD", _), ("XREADGROUP", _): self = .streams
        case ("SCAN", _): self = .scan(["key"])
        case ("SSCAN", _): self = .scan(["member"])
        case ("HSCAN", _): self = .scan(hasOption("NOVALUES", from: 3) ? ["field"] : ["field", "value"])
        case ("ZSCAN", _): self = .scan(["member", "score"])
        case ("INFO", _): self = .info
        default: self = .automatic
        }
    }

    /// Whether the elements of the outermost level are the rows. If not, that level is short and the rows are deeper.
    var hasRowsOutside: Bool {
        switch self {
        case .automatic, .pairs, .entries: true
        case .streams, .scan, .info: false
        }
    }

    /// Items of an array that make one row. Pairs come flat in RESP2; when they come nested, the grid drops the excess.
    var itemsPerRow: Int { if case .pairs = self { 2 } else { 1 } }
}

struct ReplyGrid {
    private(set) var result = ResultSet()

    init(_ reply: RESPValue, cut: RedisReply.Cut? = nil, shape: ReplyShape = .automatic, rowLimit: Int? = nil) {
        let rowLimit = rowLimit.map { max(0, $0) }
        if case .scan(let columns) = shape, cut != nil {
            fillCutScan(columns)
        } else {
            if !fill(reply, as: shape, rowLimit: rowLimit) { fill(reply) }
            if let rowLimit, result.rows.count > rowLimit {
                result.rows.removeSubrange(rowLimit...)
                result.isTruncated = true
            }
            if cut == .memory { result.notices.append("The reply was cut at \(ReplyBuilder.maximumBytes >> 20) MB.") }
        }
        if cut != nil { result.isTruncated = true }
        for index in result.columns.indices { describe(index) }
    }

    // MARK: Shapes that depend on the command

    private mutating func fill(_ reply: RESPValue, as shape: ReplyShape, rowLimit: Int?) -> Bool {
        switch shape {
        case .automatic: return false
        case .pairs(let first, let second):
            guard let pairs = reply.pairs else { return false }
            fill(pairs, columns: [first, second])
        case .entries:
            guard let rows = reply.elements?.compactMap(Self.entry), rows.count == reply.elements?.count else { return false }
            fill(rows, columns: ["id", "fields"])
        case .streams:
            guard let streams = reply.pairs else { return false }
            var rows: [ResultRow] = []
            for (stream, entries) in streams {
                guard let entries = entries.elements else { return false }
                rows += entries.compactMap(Self.entry).map { [Self.cell(stream)] + $0 }
            }
            fill(rows, columns: ["stream", "id", "fields"])
        case .scan(let columns):
            guard let parts = reply.elements, parts.count == 2, let cursor = parts[0].text, let items = parts[1].elements else { return false }
            if columns.count == 1 {
                fill(items.map { [Self.cell($0)] }, columns: columns)
            } else {
                guard let pairs = parts[1].pairs else { return false }
                fill(pairs, columns: columns)
            }
            result.notices.append(Self.scanNotice(cursor, count: result.rows.count, rowLimit: rowLimit ?? .max, isKeyList: columns == ["key"]))
        case .info:
            guard let text = reply.text else { return false }
            let entries = InfoReport(text).entries
            guard !entries.isEmpty else { return false }
            fill(entries.map { [.text($0.section), .text($0.field), .text($0.value)] }, columns: ["section", "field", "value"])
        }
        return true
    }

    /// How to go on. The next cursor is already past the elements that the row limit hides, so then it is not given.
    private static func scanNotice(_ cursor: String, count: Int, rowLimit: Int, isKeyList: Bool) -> String {
        guard count > rowLimit else { return cursor == "0" ? "The scan is complete." : "Next cursor: \(cursor)" }
        // Small hashes and sets come whole, whatever the COUNT.
        let isWhole = cursor == "0" && !isKeyList
        return "This page has \(count) elements, but the row limit is \(rowLimit). To see the others, repeat the same cursor with "
            + (isWhole ? "a higher row limit." : "a smaller COUNT or a higher row limit.")
    }

    /// Only the cursor fit in memory. It is not shown, because following it would skip the whole page.
    private mutating func fillCutScan(_ columns: [String]) {
        fill([ResultRow](), columns: columns)
        result.notices.append("This page is larger than \(ReplyBuilder.maximumBytes >> 20) MB, so it is not shown. Repeat the same cursor with a smaller COUNT.")
    }

    /// `[id, [field, value, …]]`. The fields are null for entries that were deleted but are still pending.
    private static func entry(_ value: RESPValue) -> ResultRow? {
        guard let parts = value.elements, parts.count >= 2 else { return nil }
        return [cell(parts[0]), parts[1].pairs.map { .json(RedisText.json(pairs: $0)) } ?? cell(parts[1])]
    }

    // MARK: Shapes that depend on the reply

    private mutating func fill(_ reply: RESPValue) {
        switch reply {
        // Nothing to show in a grid.
        case .status(let text) where text == "OK" || text == "QUEUED": result.commandTag = text
        case .map: fill(reply.pairs ?? [], columns: ["field", "value"])
        case .list(let items): fill(items.map { [Self.cell($0)] }, columns: ["value"])
        default: fill([[Self.cell(reply)]], columns: ["value"])
        }
    }

    private mutating func fill(_ pairs: [(first: RESPValue, second: RESPValue)], columns: [String]) {
        let hasScores = columns.last == "score"
        fill(pairs.map { [Self.cell($0.first), hasScores ? Self.score($0.second) : Self.cell($0.second)] }, columns: columns)
    }

    private mutating func fill(_ rows: [ResultRow], columns: [String]) {
        result.columns = columns.map { ResultColumn(name: $0) }
        result.rows = rows
    }

    static func cell(_ value: RESPValue) -> DBValue {
        switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .integer(let value): .int(value)
        case .double: score(value)
        case .bigNumber(let text): .decimal(text)
        case .status(let text): .text(text)
        case .string(let data): RedisText.cell(data)
        case .error(let error): .text(error.inlineText)
        case .list, .map: .json(RedisText.json(value))
        }
    }

    /// Scores are text in RESP2 and doubles in RESP3; both keep the digits of the server.
    static func score(_ value: RESPValue) -> DBValue {
        let text: String
        switch value {
        case .double(let digits): text = digits
        case .string(let data): text = String(decoding: data, as: UTF8.self)
        default: return cell(value)
        }
        // `Double` also reads hexadecimal and names such as `inf`, which are not decimal numbers.
        let isDecimal = !text.isEmpty && text.utf8.allSatisfy { "0123456789+-.eE".utf8.contains($0) } && Double(text) != nil
        if isDecimal { return .decimal(text) }
        if case .string(let data) = value { return RedisText.cell(data) }
        return .text(text)
    }

    /// Names the type of a column when all its values agree.
    private mutating func describe(_ index: Int) {
        var types = Set<ColumnType>()
        for row in result.rows {
            if let type = ColumnType(row[index]) { types.insert(type) }
            if types.count > 1 { break }
        }
        let type = types.count == 1 ? types.first ?? .string : .string
        result.columns[index].typeName = type.rawValue
        result.columns[index].kind = type.kind
    }

    private enum ColumnType: String {
        case string, integer, number, boolean, json, binary

        init?(_ value: DBValue) {
            switch value {
            case .null: return nil
            case .bool: self = .boolean
            case .int, .uint: self = .integer
            case .double, .decimal: self = .number
            case .json: self = .json
            case .bytes: self = .binary
            case .text, .temporal: self = .string
            }
        }

        var kind: ValueKind {
            switch self {
            case .string: .text
            case .integer: .integer
            case .number: .decimal
            case .boolean: .boolean
            case .json: .json
            case .binary: .binary
            }
        }
    }
}
