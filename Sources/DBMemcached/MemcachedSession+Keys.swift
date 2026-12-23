import DBCore
import DBLanguage
import Foundation

/// Keys collected from one dump. The server cannot resume a dump, so its pages are served from here.
struct KeySnapshot: Sendable {
    /// Matching keys kept in memory at once.
    static let maximumKeys = 50_000
    /// Lines examined for one page, so that a filter with few matches answers in a reasonable time.
    static let maximumLines = 5_000_000

    var glob: KeyGlob
    /// Lines of the dump that came before the ones examined here.
    var firstLine: Int
    var keys: [KeyInfo] = []
    /// Where the next snapshot starts; `nil` when this one reached the end of the dump.
    var nextLine: Int?
}

/// `<first line of the snapshot>:<index in it>`.
private struct ScanCursor {
    var line = 0
    var index = 0

    init() {}
    init(line: Int, index: Int) { self.line = line; self.index = index }
    init(_ text: String) throws {
        let parts = text.utf8.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false).map { Int(decimal: $0) }
        guard parts.count == 2, let line = parts[0], let index = parts[1] else {
            throw DBError.syntax(message: "The scan cursor is not valid.", position: nil)
        }
        self.init(line: line, index: index)
    }
    var text: String { "\(line):\(index)" }
}

/// One line of `lru_crawler metadump`: `key=<URI encoded> exp=<Unix time or -1> la=… cas=… fetch=… cls=… size=…`.
struct DumpedKey {
    var key: Data
    var expiration: Int64?
    /// Of the whole item, including the key and the header of the server.
    var size: Int?

    init(_ line: Bytes) {
        key = Data()
        for field in line.split(separator: UInt8(ascii: " ")) {
            guard let equals = field.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let value = field[(equals + 1)...]
            let name = field[..<equals]
            if name.elementsEqual("key".utf8) { key = Self.decode(value) }
            else if name.elementsEqual("exp".utf8) { expiration = Int64(decimal: value) }
            else if name.elementsEqual("size".utf8) { size = Int(decimal: value) }
        }
    }

    /// Undoes `%XX`. A `%` without two digits stays as it is.
    static func decode(_ text: Bytes) -> Data {
        var data = Data(capacity: text.count)
        var rest = text
        while let byte = rest.popFirst() {
            let digits = rest.prefix(2)
            if byte == UInt8(ascii: "%"), digits.count == 2, digits.allSatisfy({ Unicode.Scalar($0).properties.isASCIIHexDigit }),
               let decoded = UInt8(String(decoding: digits, as: UTF8.self), radix: 16) {
                data.append(decoded)
                rest.removeFirst(2)
            } else {
                data.append(byte)
            }
        }
        return data
    }
}

private enum Expiry {
    case never
    case after(seconds: Int64)
    /// The server is too old to tell.
    case unknown

    var ttl: Duration? { if case .after(let seconds) = self { .seconds(seconds) } else { nil } }
}

/// What a write needs to know about the item it replaces.
private struct ItemState {
    var flags: UInt64
    /// Zero when the server runs without CAS (`-C`).
    var cas: UInt64
    var expiry: Expiry
}

extension MemcachedSession {
    /// Relative expirations can be at most 30 days; the server reads anything larger as a Unix time.
    private static let maximumRelativeExpiration: Int64 = 60 * 60 * 24 * 30
    private static let maximumReadVersions = 1_000

    private var hasMetaGet: Bool { version.map { $0 >= .metaCommands } ?? false }

    // MARK: Listing

    /// A pattern without wildcards looks the key up, which works on every server. Otherwise lists with `lru_crawler metadump`,
    /// which walks the whole cache.
    public func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage {
        let glob = KeyGlob(pattern)
        let start = try cursor.map(ScanCursor.init) ?? ScanCursor()
        let isFirstPage = cursor == nil
        return try await perform { session in
            if let key = glob.literal {
                guard MemcachedCommand.isValidKey(key), let detail = try await session.detail(of: key) else {
                    return KeyPage(keys: [], nextCursor: nil)
                }
                return KeyPage(keys: [detail.info], nextCursor: nil)
            }
            return try await session.page(matching: glob, from: start, isFirstPage: isFirstPage, limit: max(1, limit))
        }
    }

    private func page(matching glob: KeyGlob, from start: ScanCursor, isFirstPage: Bool, limit: Int) async throws -> KeyPage {
        let snapshot: KeySnapshot
        if !isFirstPage, let kept = keySnapshot, kept.glob == glob, kept.firstLine == start.line {
            snapshot = kept
        } else {
            keySnapshot = nil
            snapshot = try await takeSnapshot(matching: glob, from: start.line)
        }
        let rest = snapshot.keys.dropFirst(start.index)
        let keys = Array(rest.prefix(limit))
        let next = keys.count < rest.count ? ScanCursor(line: start.line, index: start.index + keys.count)
            : snapshot.nextLine.map { ScanCursor(line: $0, index: 0) }
        keySnapshot = next?.line == start.line ? snapshot : nil
        return KeyPage(keys: keys, nextCursor: next?.text)
    }

    private func takeSnapshot(matching glob: KeyGlob, from firstLine: Int) async throws -> KeySnapshot {
        let now = try await serverTime()
        var snapshot = KeySnapshot(glob: glob, firstLine: firstLine)
        var line = 0
        do {
            let isComplete = try await dump(classes: "all") { bytes in
                if line >= firstLine {
                    guard snapshot.keys.count < KeySnapshot.maximumKeys, line - firstLine < KeySnapshot.maximumLines else { return false }
                    let item = DumpedKey(bytes)
                    if glob.matches(item.key) {
                        snapshot.keys.append(KeyInfo(name: KeyName.display(item.key), rawKey: item.key, type: .string,
                                                     ttl: item.expiration.map { .seconds(max(0, $0.subtractingClamped(now))) },
                                                     sizeBytes: item.size))
                    }
                }
                line += 1
                return true
            }
            snapshot.nextLine = isComplete ? nil : line
        } catch DBError.server(let error) where ["ERROR", "CLIENT_ERROR"].contains(error.code) && !error.isTemporaryCrawlerFailure {
            throw DBError.unsupported("This server does not allow listing keys. Search for an exact key instead. (\(error.message))")
        }
        return snapshot
    }

    // MARK: Reading

    public func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? {
        try Self.check(key)
        return try await perform { try await $0.detail(of: key) }
    }

    private func detail(of key: Data) async throws -> KeyDetail? {
        guard let item = try await read(key) else {
            readVersions[key] = nil
            return nil
        }
        var expiry = Expiry.unknown
        if hasMetaGet {
            // The key may expire between the two commands.
            guard let state = try await metaState(of: key) else {
                readVersions[key] = nil
                return nil
            }
            expiry = state.expiry
        }
        // Old entries only lose the check for changes made since they were read.
        if readVersions.count >= Self.maximumReadVersions { readVersions = [:] }
        readVersions[key] = item.cas
        var attributes = ["flags": String(item.flags), "cas": String(item.cas)]
        if case .unknown = expiry { attributes["ttl"] = "unknown" }
        let value = DBValue(content: item.value)
        let kind: ValueKind = if case .bytes = value { .binary } else { .text }
        return KeyDetail(
            info: KeyInfo(name: KeyName.display(key), rawKey: key, type: .string, ttl: expiry.ttl, sizeBytes: item.value.count),
            content: ResultSet(columns: [ResultColumn(name: "value", kind: kind)], rows: [[value]]), attributes: attributes)
    }

    private func read(_ key: Data) async throws -> (flags: UInt64, cas: UInt64, value: Data)? {
        try await exchange(MemcachedCommand.get(keys: [key], withCAS: true).wireData) { reader in
            guard let header = try await reader.itemHeader(withCAS: true) else { return nil }
            guard header.key == key, let cas = header.cas else {
                throw DBError.protocolViolation("The server sent an item that was not requested.")
            }
            let value = try await reader.block(of: header.length)
            guard try await reader.itemHeader(withCAS: true) == nil else {
                throw DBError.protocolViolation("The server sent an item that was not requested.")
            }
            return (header.flags, cas, value)
        }
    }

    /// `mg <key> c f t` answers `HD c<cas> f<flags> t<seconds or -1>`, or `EN` when the key does not exist.
    private func metaState(of key: Data) async throws -> ItemState? {
        try await exchange(Data("mg ".utf8) + key + Data(" c f t\r\n".utf8)) { reader in
            let line = try await reader.line()
            let fields = line.split(separator: UInt8(ascii: " "))
            guard let code = fields.first, !code.elementsEqual("EN".utf8) else { return nil }
            func token(_ letter: Character) -> Bytes? { fields.dropFirst().first { $0.first == letter.asciiValue }?.dropFirst() }
            // Versions before 1.6.10 say `OK` instead of `HD`.
            guard code.elementsEqual("HD".utf8) || code.elementsEqual("OK".utf8), let cas = token("c").flatMap({ UInt64(decimal: $0) }),
                  let flags = token("f").flatMap({ UInt64(decimal: $0) }), let ttl = token("t") else { throw ServerReply.unexpected(line) }
            if ttl.elementsEqual("-1".utf8) { return ItemState(flags: flags, cas: cas, expiry: .never) }
            guard let seconds = UInt32(decimal: ttl) else { throw ServerReply.unexpected(line) }
            return ItemState(flags: flags, cas: cas, expiry: .after(seconds: Int64(seconds)))
        }
    }

    // MARK: Writing

    public func mutate(_ mutation: KeyMutation) async throws {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        switch mutation {
        case .setString(let key, let value):
            try Self.check(key)
            try await perform { try await $0.setString(key, to: value) }
        case .setTTL(let key, let ttl):
            try Self.check(key)
            try await perform { try await $0.setTTL(key, to: ttl) }
        case .delete(let keys):
            try keys.forEach(Self.check)
            try await perform { try await $0.delete(keys) }
        case .setHashField, .deleteHashField: throw DBError.unsupported("Memcached has no hashes.")
        case .rename: throw DBError.unsupported("Memcached cannot rename a key.")
        }
    }

    private static func check(_ key: Data) throws {
        guard MemcachedCommand.isValidKey(key) else {
            throw DBError.unsupported("A Memcached key has 1 to \(MemcachedCommand.maximumKeyLength) bytes, without spaces or control characters.")
        }
    }

    private func setString(_ key: Data, to value: Data) async throws {
        let seen = readVersions[key]
        let current: ItemState? = if hasMetaGet {
            try await metaState(of: key)
        } else {
            try await read(key).map { ItemState(flags: $0.flags, cas: $0.cas, expiry: .unknown) }
        }
        guard let current else {
            guard seen == nil else { throw Self.goneError }
            guard try await sendStore(MemcachedStorage(verb: .add, key: key, value: value)) == "STORED" else { throw Self.changedError }
            return
        }
        guard seen == nil || seen == current.cas else { throw Self.changedError }
        guard let flags = UInt32(exactly: current.flags) else { throw DBError.unsupported("The flags of this key do not fit in 32 bits.") }
        let expiration: Int64 = switch current.expiry {
        // Zero means that it never expires, so a key in its last second gets one more.
        case .after(let seconds): try await self.expiration(after: max(1, seconds))
        case .never, .unknown: 0
        }
        let verb: MemcachedStorage.Verb = current.cas == 0 ? .replace : .cas(unique: current.cas)
        switch try await sendStore(MemcachedStorage(verb: verb, key: key, flags: flags, expiration: expiration, value: value)) {
        case "STORED": readVersions[key] = nil
        case "EXISTS": throw Self.changedError
        default: throw Self.goneError
        }
    }

    private func setTTL(_ key: Data, to ttl: Duration?) async throws {
        var expiration: Int64 = 0
        if let ttl {
            guard ttl > .zero else { throw DBError.unsupported("The TTL must be at least one second.") }
            let (seconds, attoseconds) = ttl.components
            expiration = try await self.expiration(after: attoseconds > 0 && seconds < .max ? seconds + 1 : seconds)
        }
        let status = try await exchange(MemcachedCommand.touch(key: key, expiration: expiration).wireData) { reader in
            try Self.status(in: try await reader.line(), of: ["TOUCHED", "NOT_FOUND"])
        }
        guard status == "TOUCHED" else { throw Self.goneError }
    }

    /// Keys that are already gone are not an error.
    private func delete(_ keys: [Data]) async throws {
        for start in stride(from: 0, to: keys.count, by: 100) {
            let batch = keys[start..<min(start + 100, keys.count)]
            try await exchange(batch.reduce(into: Data()) { $0 += MemcachedCommand.delete(key: $1).wireData }) { reader in
                var failure: DBError?
                for key in batch {
                    do {
                        _ = try Self.status(in: try await reader.line(), of: ["DELETED", "NOT_FOUND"])
                        readVersions[key] = nil
                    } catch DBError.server(let error) {
                        // The replies to the rest of the batch still have to be read.
                        failure = failure ?? .server(error)
                    }
                }
                if let failure { throw failure }
            }
        }
    }

    private static let goneError = DBError.conflict("The key no longer exists: it expired, was evicted or was deleted.")
    private static let changedError = DBError.conflict("The key changed on the server since it was read. Reload it to see the new value.")

    // MARK: Time

    private func expiration(after seconds: Int64) async throws -> Int64 {
        guard seconds > Self.maximumRelativeExpiration else { return seconds }
        let (time, isOverflow) = try await serverTime().addingReportingOverflow(seconds)
        guard !isOverflow, time <= Int32.max else { throw DBError.unsupported("Memcached cannot store an expiration after January 2038.") }
        return time
    }

    /// Unix time according to the server, which is what its expirations are compared with. The local time if it does not tell.
    private func serverTime() async throws -> Int64 {
        let local = Int64(Date.now.timeIntervalSince1970)
        if let clockOffset { return local + clockOffset }
        var time: Int64?
        do {
            try await exchange(MemcachedCommand.stats(arguments: []).wireData) { reader in
                while case let line = try await reader.line(), !line.elementsEqual("END".utf8) {
                    guard line.starts(with: "STAT ".utf8) else { throw ServerReply.unexpected(line) }
                    if line.starts(with: "STAT time ".utf8) { time = UInt32(decimal: line.dropFirst("STAT time ".utf8.count)).map(Int64.init) }
                }
            }
        } catch DBError.server {}
        let offset = time.map { $0 - local } ?? 0
        clockOffset = offset
        return local + offset
    }
}

private extension Int64 {
    func subtractingClamped(_ other: Int64) -> Int64 {
        let (result, isOverflow) = subtractingReportingOverflow(other)
        return isOverflow ? .max : result
    }
}

private extension ServerError {
    /// `ERROR locked try again later` and `ERROR an unknown error happened`: the server does allow listing keys.
    var isTemporaryCrawlerFailure: Bool { message.contains("locked") || message.contains("unknown error") }
}
