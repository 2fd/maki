import DBCore
import Foundation

enum DemoKeyValue: Sendable {
    case string(Data)
    case hash([(field: Data, value: Data)])
    case list([Data])
    case set([Data])
    case sortedSet([(member: Data, score: Double)])
    /// `fields` is a JSON object.
    case stream([(id: String, fields: String)])

    var type: KeyType {
        switch self {
        case .string: .string
        case .hash: .hash
        case .list: .list
        case .set: .set
        case .sortedSet: .sortedSet
        case .stream: .stream
        }
    }

    var sizeBytes: Int {
        switch self {
        case .string(let data): data.count
        case .hash(let fields): fields.reduce(0) { $0 + $1.field.count + $1.value.count + 16 }
        case .list(let items), .set(let items): items.reduce(0) { $0 + $1.count + 8 }
        case .sortedSet(let members): members.reduce(0) { $0 + $1.member.count + 16 }
        case .stream(let entries): entries.reduce(0) { $0 + $1.fields.utf8.count + 16 }
        }
    }

    /// The grid that `KeyDetail` describes.
    var content: ResultSet {
        let value = ResultColumn(name: "value", typeName: "string", kind: .text)
        return switch self {
        case .string(let data):
            ResultSet(columns: [value], rows: [[data.cell]])
        case .hash(let fields):
            ResultSet(columns: [ResultColumn(name: "field", typeName: "string", kind: .text), value], rows: fields.map { [$0.field.cell, $0.value.cell] })
        case .list(let items):
            ResultSet(columns: [ResultColumn(name: "index", typeName: "integer", kind: .integer), value],
                      rows: items.enumerated().map { [.int(Int64($0)), $1.cell] })
        case .set(let members):
            ResultSet(columns: [ResultColumn(name: "member", typeName: "string", kind: .text)], rows: members.map { [$0.cell] })
        case .sortedSet(let members):
            ResultSet(columns: [ResultColumn(name: "member", typeName: "string", kind: .text), ResultColumn(name: "score", typeName: "double", kind: .decimal)],
                      rows: members.map { [$0.member.cell, .double($0.score)] })
        case .stream(let entries):
            ResultSet(columns: [ResultColumn(name: "id", typeName: "string", kind: .text), ResultColumn(name: "fields", typeName: "fields", kind: .json)],
                      rows: entries.map { [.text($0.id), .json($0.fields)] })
        }
    }
}

struct DemoEntry: Sendable {
    var value: DemoKeyValue
    /// Never counts down, so that screenshots do not change.
    var ttl: Duration?
    var attributes: [String: String] = [:]
}

/// The keys of one Redis database or of a Memcached server.
struct DemoKeyspace: Sendable {
    let engine: Engine
    var entries: [Data: DemoEntry] = [:]

    // MARK: Reads

    func page(pattern: String?, cursor: String?, limit: Int) throws -> KeyPage {
        var after: Data?
        if let cursor {
            guard let key = Data(base64Encoded: cursor) else { throw DBError.server(ServerError(message: "invalid cursor", code: "ERR")) }
            after = key
        }
        let glob = pattern.map(GlobPattern.init)
        // The cursor is the last key of the previous page: keys added or deleted meanwhile do not make it skip others.
        let pending = entries.keys
            .filter { key in after.map { $0.lexicographicallyPrecedes(key) } ?? true && glob?.matches(key) ?? true }
            .sorted { $0.lexicographicallyPrecedes($1) }
        let keys = pending.prefix(max(1, limit))
        return KeyPage(keys: keys.compactMap(info), nextCursor: keys.count < pending.count ? keys.last?.base64EncodedString() : nil)
    }

    func info(_ key: Data) -> KeyInfo? {
        entries[key].map { KeyInfo(name: key.readable, rawKey: key, type: $0.value.type, ttl: $0.ttl, sizeBytes: $0.value.sizeBytes) }
    }

    func detail(of key: Data, limit: Int) -> KeyDetail? {
        guard let entry = entries[key], let info = info(key) else { return nil }
        let content = entry.value.content, isCut = content.rows.count > max(1, limit)
        return KeyDetail(info: info, content: content.finished(rowLimit: max(1, limit)), totalCount: isCut ? content.rows.count : nil, attributes: entry.attributes)
    }

    // MARK: Changes

    mutating func apply(_ mutation: KeyMutation) throws {
        if engine == .memcached {
            switch mutation {
            case .setString, .setTTL, .delete: break
            case .setHashField, .deleteHashField, .rename: throw DBError.unsupported("Memcached does not support this change.")
            }
        }
        switch mutation {
        case .setString(let key, let value):
            // Memcached stores a key that is not there. In Redis it would come back without its expiration, so the driver refuses.
            if engine == .redis {
                guard let current = entries[key]?.value else { throw Self.missingKey }
                guard current.type == .string else { throw DBError.conflict("The key changed on the server. Nothing was saved.") }
            }
            entries[key] = DemoEntry(value: .string(value), ttl: entries[key]?.ttl, attributes: entries[key]?.attributes ?? [:])
        case .setHashField(let key, let field, let value):
            guard var fields = try hash(at: key) else { throw Self.missingKey }
            if let index = fields.firstIndex(where: { $0.field == field }) { fields[index].value = value } else { fields.append((field, value)) }
            entries[key]?.value = .hash(fields)
        case .deleteHashField(let key, let field):
            guard var fields = try hash(at: key), let index = fields.firstIndex(where: { $0.field == field }) else {
                throw DBError.conflict("The field no longer exists.")
            }
            fields.remove(at: index)
            // Redis deletes a hash that gets empty.
            if fields.isEmpty { entries[key] = nil } else { entries[key]?.value = .hash(fields) }
        case .setTTL(let key, let ttl):
            guard entries[key] != nil else { throw Self.missingKey }
            if let ttl, ttl <= .zero { entries[key] = nil } else { entries[key]?.ttl = ttl }
        case .rename(let key, let target):
            guard let entry = entries[key] else { throw Self.missingKey }
            guard entries[target] == nil else { throw DBError.conflict("A key with that name already exists.") }
            entries[key] = nil
            entries[target] = entry
        case .delete(let keys):
            for key in keys { entries[key] = nil }
        }
    }

    func hash(at key: Data) throws -> [(field: Data, value: Data)]? {
        guard let entry = entries[key] else { return nil }
        guard case .hash(let fields) = entry.value else { throw Self.wrongType }
        return fields
    }

    static let missingKey = DBError.conflict("The key no longer exists.")
    static let wrongType = DBError.server(ServerError(message: "Operation against a key holding the wrong kind of value", code: "WRONGTYPE"))
}

extension Data {
    /// As text when it is UTF-8.
    var cell: DBValue { String(validating: self, as: UTF8.self).map(DBValue.text) ?? .bytes(self) }

    /// Bytes that are not UTF-8 look like `\x9f`.
    var readable: String {
        if let text = String(validating: self, as: UTF8.self) { return text }
        return map { $0 >= 0x20 && $0 < 0x7F ? String(Unicode.Scalar($0)) : "\\x" + ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}
