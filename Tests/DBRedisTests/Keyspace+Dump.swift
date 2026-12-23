import CryptoKit
import Foundation

/// `DUMP` and `RESTORE`, as the command reference tells them. The value has a form of our own, because to a client it is opaque, but it ends
/// as the real one does: two bytes with the version of the format and eight with a checksum.
extension Keyspace {
    /// Which RDB version each release writes; it reads that one and all before it.
    private static func formatVersion(_ setup: FakeRedis.Setup) -> UInt8 {
        switch setup.number {
        case 704...: 12
        case 702...: 11
        case 700...: 10
        case 500...: 9
        case 400...: 8
        case 302...: 7
        default: 6
        }
    }

    static func serialized(_ entry: Entry, _ setup: FakeRedis.Setup) -> Data {
        var output = Data()
        func add(_ part: Data) {
            withUnsafeBytes(of: UInt32(part.count).littleEndian) { output.append(contentsOf: $0) }
            output.append(part)
        }
        func add(_ text: String) { add(Data(text.utf8)) }
        add(entry.value.typeName)
        switch entry.value {
        case .string(let data): add(data)
        case .hash(let fields):
            for (field, value) in fields { [field, value, Data((entry.fieldExpirations[field].map(String.init) ?? "").utf8)].forEach { add($0) } }
        case .list(let items), .set(let items): items.forEach { add($0) }
        case .zset(let members): for (member, score) in members { add(member); add(score) }
        case .stream(let entries): for (id, fields) in entries { add(id); add(String(fields.count)); fields.forEach { add($0) } }
        case .module(_, let json): add(json)
        }
        output.append(contentsOf: [formatVersion(setup), 0])
        output.append(contentsOf: SHA256.hash(data: output).prefix(8))
        return output
    }

    private func deserialized(_ payload: Data, _ setup: FakeRedis.Setup) -> Entry? {
        var parts: [Data] = []
        var rest = payload.dropLast(10)
        while rest.count >= 4 {
            let length = rest.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
            parts.append(Data(rest.dropFirst(4).prefix(length)))
            rest = rest.dropFirst(4 + length)
        }
        guard let type = parts.first.map(text) else { return nil }
        parts.removeFirst()
        switch type {
        case "string": return Entry(value: .string(parts[0]))
        case "list": return Entry(value: .list(parts))
        case "set": return Entry(value: .set(parts))
        case "zset": return Entry(value: .zset(stride(from: 0, to: parts.count, by: 2).map { (parts[$0], text(parts[$0 + 1])) }))
        case "hash":
            var entry = Entry(value: .hash(stride(from: 0, to: parts.count, by: 3).map { (parts[$0], parts[$0 + 1]) }))
            for start in stride(from: 0, to: parts.count, by: 3) { entry.fieldExpirations[parts[start]] = Int(text(parts[start + 2])) }
            return entry
        case "stream":
            var entries: [(id: String, fields: [Data])] = []
            while !parts.isEmpty {
                let count = Int(text(parts[1])) ?? 0
                entries.append((text(parts[0]), Array(parts[2..<(2 + count)])))
                parts.removeFirst(2 + count)
            }
            return Entry(value: .stream(entries))
        default: return setup.hasModules ? Entry(value: .module(type, text(parts[0]))) : nil
        }
    }

    mutating func dumpCommand(_ name: String, _ command: [Data], _ setup: FakeRedis.Setup, _ database: Int) -> Wire? {
        switch name {
        case "DUMP": return databases[database]?[command[1]].map { .bulk(Self.serialized($0, setup)) } ?? .null
        // "-1 if the key exists but has no associated expiration time, -2 if the key does not exist."
        case "PEXPIRETIME": return .integer(databases[database]?[command[1]].map { $0.expiresAt.map { $0 + setup.clockOffset } ?? -1 } ?? -2)
        case "RESTORE": return restore(command, setup, database)
        default: return nil
        }
    }

    /// The order of the checks is the one of the real command: options, existence, expiration, value.
    private mutating func restore(_ command: [Data], _ setup: FakeRedis.Setup, _ database: Int) -> Wire {
        // REPLACE exists since 3.0 and ABSTTL since 5.0.
        guard command.count == 4 || command.count > 4 && setup.number >= 300 else { return .error("ERR wrong number of arguments for 'restore' command") }
        let options = Set(command.dropFirst(4).map { text($0).uppercased() })
        guard options.isSubset(of: setup.number >= 500 ? ["REPLACE", "ABSTTL"] : ["REPLACE"]) else { return .error("ERR syntax error") }
        let key = command[1], payload = command[3]
        if databases[database]?[key] != nil, !options.contains("REPLACE") {
            return .error(setup.number >= 300 ? "BUSYKEY Target key name already exists." : "ERR Target key name is busy.")
        }
        guard let time = Int(text(command[2])) else { return .error("ERR value is not an integer or out of range") }
        guard time >= 0 else { return .error("ERR Invalid TTL value, must be >= 0") }
        guard payload.count >= 10, payload[payload.endIndex - 9] == 0, payload[payload.endIndex - 10] <= Self.formatVersion(setup),
              payload.suffix(8).elementsEqual(SHA256.hash(data: payload.dropLast(8)).prefix(8)) else {
            return .error("ERR DUMP payload version or checksum are wrong")
        }
        guard var entry = deserialized(payload, setup) else { return .error("ERR Bad data format") }
        if time > 0 { entry.expiresAt = options.contains("ABSTTL") ? time - setup.clockOffset : Self.now + time }
        databases[database, default: [:]][key] = entry
        return .ok
    }
}
