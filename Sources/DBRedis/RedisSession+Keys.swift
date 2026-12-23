import DBCore
import DBNet
import Foundation

// MARK: Listing and reading

extension RedisSession {
    /// Bounds the work of one page. A page may come back empty with a cursor when few keys match.
    private static let maximumScanRounds = 32
    private static let maximumScanCount = 10_000
    /// Keys described in one round trip.
    private static let describeBatch = 200

    public func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage {
        try await perform { session in
            try await session.scanPage(pattern: pattern.flatMap { $0.isEmpty ? nil : $0 }, cursor: cursor ?? "0", limit: max(1, limit))
        }
    }

    private func scanPage(pattern: String?, cursor: String, limit: Int) async throws -> KeyPage {
        var cursor = cursor
        var keys: [Data] = []
        var seen = Set<Data>()
        var count = min(max(limit, 10), 1000)
        for _ in 0..<Self.maximumScanRounds {
            let filter = pattern.map { request("MATCH", $0) } ?? []
            guard let page = try await scan(request("SCAN", cursor) + filter, count: count) else { throw Self.pageTooLarge }
            // The server may return a key more than once.
            keys += page.items.compactMap(\.bytes).filter { seen.insert($0).inserted }
            (cursor, count) = (page.cursor, page.count)
            if cursor == "0" || keys.count >= limit { break }
            if page.items.isEmpty { count = min(count * 2, Self.maximumScanCount) }
        }
        return KeyPage(keys: try await describe(keys), nextCursor: cursor == "0" ? nil : cursor)
    }

    private struct ScanPage {
        var cursor: String
        var items: [RESPValue]
        /// The COUNT that it was read with.
        var count: Int
    }

    /// One page, with a smaller COUNT if it does not fit in memory. `nil` when not even the smallest page does.
    private func scan(_ command: [Data], count: Int) async throws -> ScanPage? {
        var count = count
        while true {
            let reply = try await readReplies([command + request("COUNT", count)])[0]
            if reply.cut == nil {
                if case .error(let error) = reply.value { throw error.serverError() }
                guard let parts = reply.value.elements, parts.count == 2, let cursor = parts[0].text, let items = parts[1].elements else {
                    throw DBError.unsupported("The server answered SCAN in an unknown format.")
                }
                return ScanPage(cursor: cursor, items: items, count: count)
            }
            guard count > 1 else { return nil }
            count = max(1, count / 4)
        }
    }

    private static let pageTooLarge = DBError.unsupported("This is too large to show: even the smallest page is over \(ReplyBuilder.maximumBytes >> 20) MB.")

    /// Leaves out the keys that were gone by the time of asking.
    private func describe(_ keys: [Data]) async throws -> [KeyInfo] {
        var result: [KeyInfo] = []
        result.reserveCapacity(keys.count)
        for start in stride(from: 0, to: keys.count, by: Self.describeBatch) {
            let batch = keys[start..<min(start + Self.describeBatch, keys.count)]
            let replies = try await read(batch.flatMap(Self.describing))
            for (index, key) in batch.enumerated() {
                if let info = Self.info(of: key, replies[(index * 3)..<(index * 3 + 3)]).info { result.append(info) }
            }
        }
        return result
    }

    private static func describing(_ key: Data) -> [[Data]] { [request("TYPE", key), request("PTTL", key), request("MEMORY", "USAGE", key)] }

    /// `info` is `nil` when the key does not exist. Old servers and users with few permissions get no expiration or size.
    private static func info(of key: Data, _ replies: ArraySlice<RESPValue>) -> (info: KeyInfo?, typeName: String?) {
        let replies = Array(replies)
        let typeName = replies[0].text
        let milliseconds = replies[1].integer
        guard typeName != "none", milliseconds != -2 else { return (nil, typeName) }
        let type: KeyType = switch typeName {
        case "string": .string
        case "hash": .hash
        case "list": .list
        case "set": .set
        case "zset": .sortedSet
        case "stream": .stream
        default: .other
        }
        let info = KeyInfo(name: RedisText.readable(key), rawKey: key, type: type,
                           ttl: milliseconds.flatMap { $0 >= 0 ? .milliseconds($0) : nil },
                           sizeBytes: replies[2].integer.map { Int(clamping: $0) })
        return (info, typeName)
    }

    public func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? {
        try await perform { session in try await session.detail(of: key, limit: max(1, limit)) }
    }

    private func detail(of key: Data, limit: Int) async throws -> KeyDetail? {
        let replies = try await read(Self.describing(key) + [request("OBJECT", "ENCODING", key)])
        let (info, typeName) = Self.info(of: key, replies[..<3])
        guard let info else { return nil }
        var attributes: [String: String] = [:]
        if case .string(let encoding) = replies[3] { attributes["encoding"] = RedisText.readable(encoding) }
        if info.type == .other, let typeName { attributes["type"] = typeName }
        if case .error(let error) = replies[0] { throw error.serverError() }

        guard let content = try await content(of: key, info.type, typeName: typeName, limit: limit) else { return nil }
        return KeyDetail(info: info, content: content.grid, totalCount: content.total, attributes: attributes)
    }
}

// MARK: Reading each type

extension RedisSession {
    /// Longest string that is read whole. Past it only the start is shown.
    private static let maximumPreview = 8 << 20
    /// Ends a scan that the server never finishes.
    private static let maximumElementRounds = 10_000

    /// The first elements of a key, and how many it has when they are not all.
    private struct Content {
        var grid: ResultSet
        var total: Int?

        init(_ reply: RESPValue, _ shape: ReplyShape, limit: Int, length: RESPValue) {
            grid = ReplyGrid(reply, shape: shape, rowLimit: limit).result
            if let count = length.integer.map({ Int(clamping: $0) }), count > grid.rows.count { cut(total: count) }
        }

        init(_ elements: ScannedElements, as reply: RESPValue, _ shape: ReplyShape, limit: Int) {
            self.init(reply, shape, limit: limit, length: elements.length)
            guard elements.isCut else { return }
            grid.isTruncated = true
            if grid.rows.count < limit { grid.notices.append("Showing the first \(ReplyBuilder.maximumBytes >> 20) MB.") }
        }

        mutating func cut(total count: Int) {
            grid.isTruncated = true
            total = count
        }
    }

    private struct ScannedElements {
        var length: RESPValue
        var items: [RESPValue] = []
        /// The rest does not fit in memory.
        var isCut = false
    }

    /// `nil` when the key was deleted meanwhile.
    private func content(of key: Data, _ type: KeyType, typeName: String?, limit: Int) async throws -> Content? {
        switch type {
        case .string: return try await string(key)
        case .hash:
            let fields = try await scanElements("HLEN", "HSCAN", key, limit: limit, width: 2)
            return fields.items.isEmpty ? nil : Content(fields, as: .map(fields.items), .pairs("field", "value"), limit: limit)
        case .set:
            let members = try await scanElements("SCARD", "SSCAN", key, limit: limit, width: 1)
            guard !members.items.isEmpty else { return nil }
            return renamed(Content(members, as: .list(members.items), .automatic, limit: limit), to: "member")
        case .list:
            let (length, reply) = try await range("LLEN", key, request("LRANGE", key, 0, limit - 1))
            guard let items = reply.elements, !items.isEmpty else { return nil }
            var content = Content(.list(items), .automatic, limit: limit, length: length)
            content.grid.columns.insert(ResultColumn(name: "index", typeName: "integer", kind: .integer), at: 0)
            for index in content.grid.rows.indices { content.grid.rows[index].insert(.int(Int64(index)), at: 0) }
            return content
        case .sortedSet:
            let (length, reply) = try await range("ZCARD", key, request("ZRANGE", key, 0, limit - 1, "WITHSCORES"))
            guard reply.elements?.isEmpty == false else { return nil }
            return Content(reply, .pairs("member", "score"), limit: limit, length: length)
        case .stream:
            let (length, reply) = try await range("XLEN", key, request("XRANGE", key, "-", "+", "COUNT", limit))
            return Content(reply, .entries, limit: limit, length: length)
        case .other: return try await other(key, typeName: typeName)
        }
    }

    private func range(_ lengthCommand: String, _ key: Data, _ command: [Data]) async throws -> (length: RESPValue, reply: RESPValue) {
        let replies = try await read([request(lengthCommand, key), command])
        if case .error(let error) = replies[1] { throw error.serverError() }
        return (replies[0], replies[1])
    }

    private func string(_ key: Data) async throws -> Content? {
        // GETRANGE answers an empty string for a key that does not exist, so EXISTS tells them apart.
        let replies = try await read([request("STRLEN", key), request("GETRANGE", key, 0, Self.maximumPreview - 1), request("EXISTS", key)])
        if case .error(let error) = replies[1] { throw error.serverError() }
        guard replies[2] != .integer(0) else { return nil }
        var content = Content(replies[1], .automatic, limit: 1, length: .null)
        if let length = replies[0].integer, length > Self.maximumPreview {
            content.grid.isTruncated = true
            content.grid.notices.append("Showing the first \(Self.maximumPreview >> 20) MB of \(length >> 20) MB.")
        }
        return content
    }

    /// Reads up to `limit` elements with HSCAN or SSCAN, as many as fit in memory together, without the repetitions that a
    /// scan allows. `width` is how many items of the reply make one element.
    private func scanElements(_ lengthCommand: String, _ command: String, _ key: Data, limit: Int, width: Int) async throws -> ScannedElements {
        var elements = ScannedElements(length: try await read([request(lengthCommand, key)])[0])
        var seen = Set<RESPValue>()
        var keptBytes = 0
        var cursor = "0"
        var count = min(max(limit, 10), 1000)
        for _ in 0..<Self.maximumElementRounds {
            guard let page = try await scan(request(command, key, cursor), count: count) else {
                guard !elements.items.isEmpty else { throw Self.pageTooLarge }
                elements.isCut = true
                break
            }
            for start in stride(from: 0, to: page.items.count - width + 1, by: width) where seen.insert(page.items[start]).inserted {
                let element = page.items[start..<start + width]
                keptBytes += element.reduce(0) { $0 + ReplyBuilder.cost(of: $1) }
                guard keptBytes <= ReplyBuilder.maximumBytes else {
                    elements.isCut = true
                    break
                }
                elements.items += element
            }
            (cursor, count) = (page.cursor, page.count)
            if elements.isCut || cursor == "0" || elements.items.count / width >= limit { break }
        }
        return elements
    }

    /// Types that modules add. Only JSON has a readable form.
    private func other(_ key: Data, typeName: String?) async throws -> Content? {
        if typeName == "ReJSON-RL", case .string(let json) = try await read([request("JSON.GET", key)])[0] {
            var content = Content(.null, .automatic, limit: 1, length: .null)
            content.grid.rows = [[.json(RedisText.readable(json))]]
            content.grid.columns = [ResultColumn(name: "value", typeName: "json", kind: .json)]
            return content
        }
        var content = Content(.list([]), .automatic, limit: 1, length: .null)
        content.grid = ResultSet(notices: ["This type of key has no preview. Use its own commands in the console."])
        return content
    }

    private func renamed(_ content: Content, to name: String) -> Content {
        var content = content
        for index in content.grid.columns.indices { content.grid.columns[index].name = name }
        return content
    }
}
