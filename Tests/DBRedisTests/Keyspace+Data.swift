import Darwin
import Foundation

extension Keyspace {
    private static let wrongType = Wire.error("WRONGTYPE Operation against a key holding the wrong kind of value")

    mutating func dataCommand(_ name: String, _ command: [Data], _ setup: FakeRedis.Setup, _ database: Int) -> Wire {
        // "Keys are expired in two ways: a passive way and an active way." The first one is enough here.
        for key in name == "SCAN" ? Array((databases[database] ?? [:]).keys) : Array(command.dropFirst()) {
            if let time = databases[database]?[key]?.expiresAt, time <= Self.now { databases[database]?[key] = nil }
        }
        if name == "SCAN" { return scanKeys(command, setup, database) }
        guard command.count > 1 else { return .error("ERR wrong number of arguments for '\(name.lowercased())' command") }
        // MEMORY USAGE and OBJECT ENCODING have the key after the subcommand.
        let key = ["MEMORY", "OBJECT"].contains(name) ? command.last ?? Data() : command[1]
        let entry = databases[database]?[key]
        switch name {
        case "TYPE": return .simple(entry?.value.typeName ?? "none")
        // "-1 if the key exists but has no associated expiration, -2 if the key does not exist."
        case "PTTL": return .integer(entry.map { $0.expiresAt.map { $0 - Self.now } ?? -1 } ?? -2)
        case "EXISTS": return .integer(entry == nil ? 0 : 1)
        case "MEMORY": return entry == nil ? .null : .integer(56)
        case "OBJECT": return entry == nil ? .null : .text("listpack")
        case "DEL", "UNLINK":
            return .integer(command.dropFirst().count { databases[database]?.removeValue(forKey: $0) != nil })
        case "PEXPIRE":
            guard entry != nil, let milliseconds = Int(text(command[2])) else { return .integer(0) }
            databases[database]?[key]?.expiresAt = Self.now + milliseconds
            return .integer(1)
        case "PERSIST":
            guard entry?.expiresAt != nil else { return .integer(0) }
            databases[database]?[key]?.expiresAt = nil
            return .integer(1)
        case "RENAMENX":
            guard let entry else { return .error("ERR no such key") }
            guard databases[database]?[command[2]] == nil else { return .integer(0) }
            databases[database]?[key] = nil
            databases[database]?[command[2]] = entry
            return .integer(1)
        case "MGET": return .array(command.dropFirst().map { databases[database]?[$0]?.string.map { .bulk($0) } ?? .null })
        case "SET": return set(command, setup, database)
        case "HSET", "HDEL", "HPEXPIRETIME", "HPEXPIREAT": return changeHash(name, command, database)
        default: return dumpCommand(name, command, setup, database) ?? read(name, command, entry?.value, setup)
        }
    }

    private mutating func set(_ command: [Data], _ setup: FakeRedis.Setup, _ database: Int) -> Wire {
        var options = command.dropFirst(3).map { text($0).uppercased() }
        let isConditional = options.first == "XX"
        if isConditional { options.removeFirst() }
        // "Any previous time to live associated with the key is discarded on successful SET operation."
        var expiresAt: Int?
        switch options.first {
        case nil: break
        case "KEEPTTL" where setup.number >= 600: expiresAt = databases[database]?[command[1]]?.expiresAt
        case "PX": expiresAt = Self.now + (Int(options[1]) ?? 0)
        default: return .error("ERR syntax error")
        }
        // "The key doesn't exist and XX/IFEQ/IFDEQ was specified. The key was not created."
        if isConditional, databases[database]?[command[1]] == nil { return .null }
        databases[database, default: [:]][command[1]] = Entry(value: .string(command[2]), expiresAt: expiresAt)
        return .ok
    }

    private mutating func changeHash(_ name: String, _ command: [Data], _ database: Int) -> Wire {
        let key = command[1]
        var entry = databases[database]?[key] ?? Entry(value: .hash([]))
        guard case .hash(var fields) = entry.value else { return Self.wrongType }
        let field = name.hasPrefix("HPEX") ? command[command.count - 1] : command[2]
        let index = fields.firstIndex { $0.field == field }
        switch name {
        case "HPEXPIRETIME": return .array([.integer(index == nil ? -2 : entry.fieldExpirations[field] ?? -1)])
        case "HPEXPIREAT":
            guard index != nil else { return .array([.integer(-2)]) }
            entry.fieldExpirations[field] = Int(text(command[2]))
            databases[database]?[key] = entry
            return .array([.integer(1)])
        case "HDEL":
            guard let index else { return .integer(0) }
            fields.remove(at: index)
        default:
            if let index { fields[index].value = command[3] } else { fields.append((field, command[3])) }
        }
        // "Field expirations will only be cleared by commands that delete or overwrite the contents of the hash fields."
        entry.fieldExpirations[field] = nil
        entry.value = .hash(fields)
        databases[database, default: [:]][key] = fields.isEmpty ? nil : entry
        return .integer(name == "HSET" && index != nil ? 0 : 1)
    }

    // MARK: Reading

    private func read(_ name: String, _ command: [Data], _ value: Value?, _ setup: FakeRedis.Setup) -> Wire {
        switch (name, value) {
        case ("GET", nil), ("JSON.GET", nil): return .null
        case ("GET", .string(let data)): return .bulk(data)
        case ("STRLEN", nil), ("HLEN", nil), ("LLEN", nil), ("SCARD", nil), ("ZCARD", nil), ("XLEN", nil): return .integer(0)
        case ("STRLEN", .string(let data)): return .integer(data.count)
        case ("GETRANGE", nil): return .bulk(Data())
        case ("GETRANGE", .string(let data)):
            let range = bounds(command[2], command[3], count: data.count)
            return .bulk(Data(data.dropFirst(range.lowerBound).prefix(range.count)))
        case ("HLEN", .hash(let fields)): return .integer(fields.count)
        case ("HGETALL", .hash(let fields)): return .map(fields.map { (.bulk($0.field), .bulk($0.value)) })
        case ("HGETALL", nil): return .map([])
        case ("HSCAN", .hash(let fields)): return scan(fields.map { [.bulk($0.field), .bulk($0.value)] }, command, setup, from: 2)
        case ("SCARD", .set(let members)): return .integer(members.count)
        case ("SMEMBERS", .set(let members)): return .set(members.map { .bulk($0) })
        case ("SSCAN", .set(let members)): return scan(members.map { [.bulk($0)] }, command, setup, from: 2)
        case ("HSCAN", nil), ("SSCAN", nil): return .array([.text("0"), .array([])])
        case ("LLEN", .list(let items)): return .integer(items.count)
        case ("LRANGE", .list(let items)):
            let range = bounds(command[2], command[3], count: items.count)
            return .array(items[range].map { .bulk($0) })
        case ("LRANGE", nil), ("ZRANGE", nil), ("XRANGE", nil): return .array([])
        case ("ZCARD", .zset(let members)): return .integer(members.count)
        case ("ZRANGE", .zset(let members)): return sortedRange(members, command)
        case ("XLEN", .stream(let entries)): return .integer(entries.count)
        case ("XRANGE", .stream(let entries)):
            let count = command.count > 5 ? Int(text(command[5])) ?? entries.count : entries.count
            return .array(entries.prefix(count).map { .array([.text($0.id), .array($0.fields.map { .bulk($0) })]) })
        case ("JSON.GET", .module(_, let json)): return .text(json)
        case ("BLPOP", _): return .nullArray
        case ("INCR", _): return .integer(1)
        default: return Self.wrongType
        }
    }

    private func sortedRange(_ members: [(member: Data, score: String)], _ command: [Data]) -> Wire {
        let part = members[bounds(command[2], command[3], count: members.count)]
        guard command.count > 4, text(command[4]).uppercased() == "WITHSCORES" else { return .array(part.map { .bulk($0.member) }) }
        return .scored(Array(part))
    }

    /// Inclusive indexes; negative ones count from the end.
    private func bounds(_ start: Data, _ stop: Data, count: Int) -> Range<Int> {
        let first = Int(text(start)) ?? 0, last = Int(text(stop)) ?? 0
        let from = min(max(first < 0 ? count + first : first, 0), count)
        return from..<max(from, min((last < 0 ? count + last : last) + 1, count))
    }

    // MARK: Scanning

    private func scanKeys(_ command: [Data], _ setup: FakeRedis.Setup, _ database: Int) -> Wire {
        let keys = (databases[database] ?? [:]).keys.sorted { $0.lexicographicallyPrecedes($1) }
        return scan(keys.map { [.bulk($0)] }, command, setup, from: 1) { index, pattern in fnmatch(pattern, text(keys[index]), 0) == 0 }
    }

    /// The cursor is a position. "The MATCH filter is applied after elements are retrieved from the collection", so a page
    /// may be empty before the end.
    private func scan(_ items: [[Wire]], _ command: [Data], _ setup: FakeRedis.Setup, from cursorIndex: Int,
                      isMatch: (Int, String) -> Bool = { _, _ in true }) -> Wire {
        guard let cursor = Int(text(command[cursorIndex])) else { return .error("ERR invalid cursor") }
        var count = 10
        var pattern: String?
        for index in stride(from: cursorIndex + 1, to: command.count - 1, by: 2) {
            switch text(command[index]).uppercased() {
            case "COUNT": count = Int(text(command[index + 1])) ?? count
            case "MATCH": pattern = text(command[index + 1])
            default: return .error("ERR syntax error")
            }
        }
        let start = setup.repeatsInScans && cursor > 0 ? cursor - 1 : cursor
        let end = min(cursor + count, items.count)
        let page = (min(start, end)..<end).filter { index in pattern.map { isMatch(index, $0) } ?? true }
        return .array([.text(end == items.count ? "0" : String(end)), .array(page.flatMap { items[$0] })])
    }
}

private extension Keyspace.Entry {
    var string: Data? { if case .string(let data) = value { data } else { nil } }
}
