import DBCore
import DBLanguage
import Foundation

extension MemcachedSession {
    public func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let commands = try MemcachedCommandParser.parse(text)
        if purpose.isReadOnly {
            guard commands.count <= 1 else { throw DBError.unsupported("A read-only session runs one command at a time.") }
            if let reason = commands.lazy.compactMap(ReadOnlyRules.violation).first { throw DBError.unsupported(reason) }
        }
        return try await perform(timeout: options.timeout) { session in
            var results: [ResultSet] = []
            for command in commands { results.append(try await session.run(command, rowLimit: options.rowLimit)) }
            return results
        }
    }

    private func run(_ command: MemcachedCommand, rowLimit: Int?) async throws -> ResultSet {
        let start = ContinuousClock.now
        let limit = max(0, rowLimit ?? .max)
        var result = switch command {
        case .get(let keys, let withCAS), .getAndTouch(_, let keys, let withCAS):
            try await items(command, keys: keys, withCAS: withCAS, limit: limit)
        case .store(let item): try await store(item)
        case .delete, .touch, .flushAll, .verbosity: try await status(command)
        case .increment, .decrement: try await arithmetic(command)
        case .stats: try await stats(command, limit: limit)
        case .version: try await versionResult()
        case .metadump(let classes): try await dumpResult(classes: classes, limit: limit)
        case .meta(let meta): try await metaResult(command, meta: meta, limit: limit)
        }
        result.duration = start.duration(to: .now)
        return result
    }

    // MARK: Items

    private func items(_ command: MemcachedCommand, keys: [Data], withCAS: Bool, limit: Int) async throws -> ResultSet {
        let requested = Set(keys)
        var result = ResultSet(columns: [
            ResultColumn(name: "key", kind: .text), ResultColumn(name: "value", kind: .text), ResultColumn(name: "flags", kind: .integer),
        ] + (withCAS ? [ResultColumn(name: "cas", kind: .integer)] : []))
        var found: Set<Data> = []
        try await exchange(command.wireData) { reader in
            while let item = try await reader.itemHeader(withCAS: withCAS) {
                guard requested.contains(item.key), result.rows.count < keys.count else {
                    throw DBError.protocolViolation("The server sent an item that was not requested.")
                }
                guard result.rows.count < limit else {
                    result.isTruncated = true
                    return retireConnection()
                }
                let value = DBValue(content: try await reader.block(of: item.length))
                found.insert(item.key)
                result.rows.append([.text(KeyName.display(item.key)), value, .integer(item.flags)] + (item.cas.map { [.integer($0)] } ?? []))
            }
        }
        let missing = requested.count - found.count
        if missing > 0, !result.isTruncated { result.notices = [missing == 1 ? "1 key was not found." : "\(missing) keys were not found."] }
        return result
    }

    // MARK: Commands with one line of reply

    private func store(_ item: MemcachedStorage) async throws -> ResultSet {
        let status = try await sendStore(item)
        return ResultSet(affectedRows: status == "STORED" ? 1 : 0, commandTag: status)
    }

    /// `STORED`, `NOT_STORED`, `EXISTS` or `NOT_FOUND`.
    func sendStore(_ item: MemcachedStorage) async throws -> String {
        // Servers before 1.6 do not skip the value after rejecting its header: they run it as commands.
        guard Int32(exactly: item.expiration) != nil else {
            throw DBError.unsupported("Memcached cannot store an expiration after January 2038.")
        }
        guard item.value.count <= ReplyReader.maximumValue else {
            throw DBError.unsupported("The value has \(item.value.count) bytes; the limit is \(ReplyReader.maximumValue).")
        }
        return try await exchangeWithBlock(MemcachedCommand.store(item).wireData) { reader in
            try Self.status(in: try await reader.line(), of: ["STORED", "NOT_STORED", "EXISTS", "NOT_FOUND"])
        }
    }

    /// For requests with a data block. After an error it is not certain that the server skipped the block, so the connection is not used again.
    private func exchangeWithBlock<Value>(_ request: Data, read: (ReplyReader) async throws -> Value) async throws -> Value {
        try await exchange(request) { reader in
            do {
                return try await read(reader)
            } catch DBError.server(let error) {
                retireConnection()
                throw DBError.server(error)
            }
        }
    }

    private func status(_ command: MemcachedCommand) async throws -> ResultSet {
        let status = try await exchange(command.wireData) { reader in
            try Self.status(in: try await reader.line(), of: ["OK", "DELETED", "TOUCHED", "NOT_FOUND"])
        }
        return ResultSet(affectedRows: status == "OK" ? nil : status == "NOT_FOUND" ? 0 : 1, commandTag: status)
    }

    static func status(in line: Bytes, of expected: [String]) throws -> String {
        guard let status = expected.first(where: { line.elementsEqual($0.utf8) }) else { throw ServerReply.unexpected(line) }
        return status
    }

    /// The new value, which the server may pad with spaces, or `NOT_FOUND`.
    private func arithmetic(_ command: MemcachedCommand) async throws -> ResultSet {
        try await exchange(command.wireData) { reader in
            let line = try await reader.line()
            if line.elementsEqual("NOT_FOUND".utf8) { return ResultSet(affectedRows: 0, commandTag: "NOT_FOUND") }
            guard let value = UInt64(decimal: line.prefix { $0 != 0x20 }) else { throw ServerReply.unexpected(line) }
            return ResultSet(columns: [ResultColumn(name: "value", kind: .integer)], rows: [[.integer(value)]], affectedRows: 1)
        }
    }

    private func versionResult() async throws -> ResultSet {
        let info = try await exchange(MemcachedCommand.version.wireData) { try await Self.readVersion($0) }
        return ResultSet(columns: [ResultColumn(name: "version", kind: .text)], rows: [[.text(info.version)]])
    }

    // MARK: Statistics

    /// `STAT <name> <value>`, but also `ITEM <key> [<size> b; <time> s]` from `cachedump` and `PREFIX <name> <counters>` from `detail dump`.
    private func stats(_ command: MemcachedCommand, limit: Int) async throws -> ResultSet {
        var result = ResultSet(columns: [ResultColumn(name: "name", kind: .text), ResultColumn(name: "value", kind: .text)])
        try await exchange(command.wireData) { reader in
            while true {
                let line = try await reader.line()
                if line.elementsEqual("END".utf8) { return }
                if let status = try? Self.status(in: line, of: ["OK", "RESET"]), result.rows.isEmpty {
                    result = ResultSet(commandTag: status)
                    return
                }
                let fields = line.split(separator: UInt8(ascii: " "), maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count > 1, ["STAT", "ITEM", "PREFIX"].contains(where: { fields[0].elementsEqual($0.utf8) }) else {
                    throw ServerReply.unexpected(line)
                }
                guard result.rows.count < limit else {
                    result.isTruncated = true
                    return retireConnection()
                }
                result.rows.append([.text(KeyName.display(Data(fields[1]))), DBValue(word: fields.count > 2 ? fields[2] : [])])
            }
        }
        return result
    }

    // MARK: Key list

    private func dumpResult(classes: String, limit: Int) async throws -> ResultSet {
        var table = FieldTable()
        var isTruncated = false
        try await dump(classes: classes) { line in
            guard table.rows.count < limit else {
                isTruncated = true
                return false
            }
            table.append(line.split(separator: UInt8(ascii: " ")), decode: DumpedKey.decode)
            return true
        }
        return ResultSet(columns: table.columns, rows: table.paddedRows, isTruncated: isTruncated)
    }

    /// Sends the lines of `lru_crawler metadump` to `body` until it returns false. Returns whether it saw the whole list.
    @discardableResult
    func dump(classes: String, _ body: (Bytes) throws -> Bool) async throws -> Bool {
        // The server may have changed while the connection was lost, so ask about the one that will answer.
        try await openStream()
        if let version, version < .metadumpEnd {
            throw DBError.unsupported("Listing keys needs Memcached 1.5.4 or later; this server reports version \(serverInfo.version). "
                + "Search for an exact key instead.")
        }
        // Only one client at a time can use the crawler, which the server also runs on its own for a moment every now and then.
        var retryDelays: [Duration] = [.milliseconds(100), .milliseconds(300), .milliseconds(900)]
        while true {
            do {
                return try await exchange(MemcachedCommand.metadump(classes: classes).wireData) { reader in
                    let isComplete = try await reader.dump(idleTimeout: idleTimeout, body)
                    if !isComplete { retireConnection() }
                    return isComplete
                }
            } catch DBError.server(let error) where error.code == ServerReply.busyCode && !retryDelays.isEmpty {
                do { try await Task.sleep(for: retryDelays.removeFirst()) } catch { throw DBError.cancelled }
            }
        }
    }

    // MARK: Meta commands

    private func metaResult(_ command: MemcachedCommand, meta: MemcachedMeta, limit: Int) async throws -> ResultSet {
        // An older server would reject the header and then run the value as a command.
        let required = meta.verb == .set ? MemcachedVersion.metaSet : MemcachedVersion.metaCommands
        guard let version, version >= required else {
            throw DBError.unsupported("“\(meta.verb.rawValue)” needs a newer Memcached server; this one reports version \(serverInfo.version).")
        }
        let read = { (reader: ReplyReader) in try await MetaReply.read(from: reader, to: meta.verb) }
        var result = meta.value == nil ? try await exchange(command.wireData, read: read) : try await exchangeWithBlock(command.wireData, read: read)
        if result.rows.count > limit {
            result.rows = []
            result.isTruncated = true
        }
        return result
    }
}

/// Rows made of `name=value` fields. The server documents that the names can change, so the columns are the ones it sends.
struct FieldTable {
    private(set) var columns: [ResultColumn] = []
    private(set) var rows: [ResultRow] = []
    private var positions: [String: Int] = [:]
    /// The server sends about ten; a broken one must not create a column per row.
    private static let maximumColumns = 64

    mutating func append(_ fields: [Bytes], decode: (Bytes) -> Data = { Data($0) }) {
        var row = ResultRow(repeating: .null, count: columns.count)
        for field in fields {
            let parts = field.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].count <= 64 else { continue }
            let name = ServerReply.printable(parts[0])
            let value = name == "key" ? DBValue.text(KeyName.display(decode(parts[1]))) : DBValue(word: parts[1])
            if let position = positions[name] {
                row[position] = value
            } else if columns.count < Self.maximumColumns {
                positions[name] = columns.count
                columns.append(ResultColumn(name: name, kind: value.isNumeric ? .integer : .text))
                row.append(value)
            }
        }
        rows.append(row)
    }

    /// Fields that only later rows have are NULL in the earlier ones.
    var paddedRows: [ResultRow] {
        rows.map { $0.count == columns.count ? $0 : $0 + ResultRow(repeating: .null, count: columns.count - $0.count) }
    }
}

/// `<code> <flags>*`, `VA <size> <flags>*` with a data block, and `ME <key> <name>=<value>*`.
enum MetaReply {
    static func read(from reader: ReplyReader, to verb: MemcachedMeta.Verb) async throws -> ResultSet {
        let line = try await reader.line()
        let fields = line.split(separator: UInt8(ascii: " "))
        let code = fields.first.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let isWrite = verb == .set || verb == .delete || verb == .arithmetic
        switch code {
        // Versions before 1.6.10 say `OK` instead of `HD`.
        case "HD", "OK":
            return row(flags: fields.dropFirst(), code: code, affectedRows: isWrite ? 1 : nil)
        case "VA":
            guard fields.count > 1, let length = Int(decimal: fields[1]) else { throw ServerReply.unexpected(line) }
            let value = DBValue(content: try await reader.block(of: length))
            return row(flags: fields.dropFirst(2), value: value, code: code, affectedRows: isWrite ? 1 : nil)
        case "ME" where verb == .debug && fields.count > 1:
            var table = FieldTable()
            table.append([Bytes("key=".utf8) + fields[1]] + fields.dropFirst(2))
            return ResultSet(columns: table.columns, rows: table.paddedRows, commandTag: code)
        case "MN" where verb == .noop:
            return ResultSet(commandTag: code)
        case "EN", "NF": return ResultSet(affectedRows: isWrite ? 0 : nil, commandTag: code, notices: ["The key does not exist."])
        case "NS": return ResultSet(affectedRows: 0, commandTag: code, notices: ["Nothing was stored."])
        case "EX": return ResultSet(affectedRows: 0, commandTag: code, notices: ["The item changed since that CAS value was read."])
        default: throw ServerReply.unexpected(line)
        }
    }

    private static let names: [UInt8: String] = [
        UInt8(ascii: "c"): "cas", UInt8(ascii: "f"): "flags", UInt8(ascii: "h"): "hit", UInt8(ascii: "k"): "key",
        UInt8(ascii: "l"): "last_access", UInt8(ascii: "O"): "opaque", UInt8(ascii: "s"): "size", UInt8(ascii: "t"): "ttl",
        UInt8(ascii: "b"): "base64", UInt8(ascii: "W"): "won", UInt8(ascii: "X"): "stale", UInt8(ascii: "Z"): "already_won",
    ]

    private static func row(flags: some Sequence<Bytes>, value: DBValue? = nil, code: String, affectedRows: Int?) -> ResultSet {
        var result = ResultSet(affectedRows: affectedRows, commandTag: code)
        var row: ResultRow = []
        for flag in flags {
            guard let letter = flag.first else { continue }
            let token = flag.dropFirst()
            let isText = letter == UInt8(ascii: "k") || letter == UInt8(ascii: "O")
            let content = token.isEmpty ? .bool(true) : isText ? .text(KeyName.display(Data(token))) : DBValue(word: token)
            let kind: ValueKind = token.isEmpty ? .boolean : content.isNumeric ? .integer : .text
            result.columns.append(ResultColumn(name: names[letter] ?? KeyName.display(Data([letter])), kind: kind))
            row.append(content)
        }
        if let value {
            result.columns.append(ResultColumn(name: "value", kind: .text))
            row.append(value)
        }
        if !row.isEmpty { result.rows = [row] }
        return result
    }
}

extension DBValue {
    static func integer(_ number: UInt64) -> DBValue { Int64(exactly: number).map(DBValue.int) ?? .uint(number) }
}
