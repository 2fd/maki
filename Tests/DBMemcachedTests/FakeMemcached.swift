import DBCore
import Foundation
import Synchronization

/// A small memcached written from `doc/protocol.txt` (master, 1.6.x), section by section, without looking at the client.
/// Details that the document leaves open come from the server itself, and say so.
final class FakeMemcached: Sendable {
    struct Options: Sendable {
        var version = "1.6.21"
        /// `-C` turns CAS off: every item reports 0.
        var hasCAS = true
        /// First line of the answer to `lru_crawler metadump`, when it is not allowed or fails.
        var crawlerRefusal: String?
        /// How many times the crawler says that it is busy before it works.
        var busyReplies = 0
        /// Seconds the clock of the server is ahead.
        var clockSkew: Int64 = 0
        /// Runs before a command is answered, e.g. to change an item between two commands of the client.
        var beforeCommand: (@Sendable (FakeMemcached, String) -> Void)?
        /// Commands that are never answered.
        var ignores: @Sendable (String) -> Bool = { _ in false }
    }

    struct Item: Sendable {
        var value: Data
        var flags: UInt32 = 0
        /// Unix time; `nil` never expires.
        var expiration: Int64?
        var cas: UInt64 = 0
    }

    private struct State {
        var items: [Data: Item] = [:]
        /// Order of the dump.
        var order: [Data] = []
        var lastCAS: UInt64 = 0
        var commands: [String] = []
        var busyReplies: Int
    }

    let options: Options
    private let state: Mutex<State>
    private let listener = Mutex<LoopbackServer?>(nil)
    var server: LoopbackServer { listener.withLock { $0! } }

    /// Command lines received, without `version`, which every connection starts with.
    var commands: [String] { state.withLock { $0.commands.filter { $0 != "version" } } }
    var now: Int64 { Int64(Date.now.timeIntervalSince1970) + options.clockSkew }

    init(_ options: Options = Options()) async throws {
        self.options = options
        state = Mutex(State(busyReplies: options.busyReplies))
        let server = try await LoopbackServer { [weak self] peer, _ in
            var buffer = Data()
            while case let data = try await peer.receive(), !data.isEmpty {
                buffer.append(data)
                while let answer = self?.answer(&buffer) {
                    guard let answer = answer.data else { return peer.close() }
                    var rest = answer[...]
                    while !rest.isEmpty {
                        try await peer.send(Data(rest.prefix(1 << 18)))
                        rest = rest.dropFirst(1 << 18)
                    }
                }
            }
        }
        listener.withLock { $0 = server }
    }

    // MARK: State, for the tests

    func item(_ key: String) -> Item? { state.withLock { live(Data(key.utf8), in: &$0) } }

    func set(_ key: String, _ value: String, flags: UInt32 = 0, ttl: Int64? = nil) { set(Data(key.utf8), Data(value.utf8), flags: flags, ttl: ttl) }

    func set(_ key: Data, _ value: Data, flags: UInt32 = 0, ttl: Int64? = nil) {
        state.withLock { store(key, Item(value: value, flags: flags, expiration: ttl.map { now + $0 }), in: &$0) }
    }

    func remove(_ key: String) { state.withLock { remove(Data(key.utf8), in: &$0) } }

    // MARK: Protocol

    /// `data` is `nil` to close the connection.
    private struct Answer { var data: Data? }

    /// Consumes one request. `nil` when more bytes are needed.
    private func answer(_ buffer: inout Data) -> Answer? {
        guard let end = buffer.firstIndex(of: 0x0A) else { return nil }
        let line = String(decoding: buffer[..<end].last == 0x0D ? buffer[..<end].dropLast() : buffer[..<end], as: UTF8.self)
        // Keys are compared as the bytes that came.
        let words = buffer[..<end].split(whereSeparator: { $0 == 0x20 || $0 == 0x0D }).map { Data($0) }
        let bodyStart = end + 1
        let verb = words.first.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let texts = words.map { String(decoding: $0, as: UTF8.self) }

        // "First, the client sends a command line […]. After this line, the client sends the data block."
        let hasBlock = ["set", "add", "replace", "append", "prepend", "cas"].contains(verb) || (verb == "ms" && isMeta(1, 6, 10))
        var block: Data?
        var consumed = bodyStart
        if hasBlock {
            let header = verb == "ms" ? words.count >= 3 : words.count == (verb == "cas" ? 6 : 5) && UInt32(texts[2]) != nil && Int32(texts[3]) != nil
            let length = words.count > (verb == "ms" ? 2 : 4) ? Int(texts[verb == "ms" ? 2 : 4]) : nil
            guard header, words[1].count <= 250, let length, length >= 0 else {
                // memcached.c of 1.5.22 returns here and reads the block as the next command; 1.6 skips it.
                if isMeta(1, 6, 0), let length, length >= 0 {
                    guard buffer.count - (bodyStart - buffer.startIndex) >= length + 2 else { return nil }
                    consumed += length + 2
                }
                buffer = Data(buffer[consumed...])
                log(line)
                return Answer(data: Data("CLIENT_ERROR bad command line format\r\n".utf8))
            }
            guard buffer.count - (bodyStart - buffer.startIndex) >= length + 2 else { return nil }
            consumed += length + 2
            let data = Data(buffer[bodyStart..<consumed])
            if data.suffix(2) == Data("\r\n".utf8) { block = data.dropLast(2) }
        }
        buffer = Data(buffer[consumed...])
        log(line)
        if options.ignores(line) { return Answer(data: Data()) }
        options.beforeCommand?(self, line)
        if verb == "quit" { return Answer(data: nil) }
        if hasBlock, block == nil { return Answer(data: Data("CLIENT_ERROR bad data chunk\r\n".utf8)) }
        return Answer(data: state.withLock { reply(verb, words, texts, block: block.map { Data($0) }, in: &$0) })
    }

    private func log(_ line: String) { state.withLock { $0.commands.append(line) } }

    private func isMeta(_ minimum: Int...) -> Bool {
        !options.version.split(separator: ".").compactMap { Int($0) }.lexicographicallyPrecedes(minimum)
    }

    private func reply(_ verb: String, _ words: [Data], _ texts: [String], block: Data?, in state: inout State) -> Data {
        func line(_ text: String) -> Data { Data((text + "\r\n").utf8) }
        switch verb {
        case "version": return line("VERSION \(options.version)")
        case "get", "gets":
            guard words.count > 1 else { return line("ERROR") }
            return words.dropFirst().reduce(into: Data()) { $0 += valueBlock($1, withCAS: verb == "gets", in: &state) } + line("END")
        case "gat", "gats":
            guard words.count > 2, let time = Int32(texts[1]) else { return line("CLIENT_ERROR invalid exptime argument") }
            return words.dropFirst(2).reduce(into: Data()) { data, key in
                if live(key, in: &state) != nil { state.items[key]?.expiration = expiration(time) }
                data += valueBlock(key, withCAS: verb == "gats", in: &state)
            } + line("END")
        case "set", "add", "replace", "append", "prepend", "cas":
            guard let block else { return line("CLIENT_ERROR bad data chunk") }
            // "SERVER_ERROR object too large for cache" (t/stats.t); the default limit is 1 MB.
            guard block.count <= 1 << 20 else { return line("SERVER_ERROR object too large for cache") }
            let key = words[1]
            let old = live(key, in: &state)
            var item = Item(value: block, flags: UInt32(texts[2]) ?? 0, expiration: expiration(Int32(texts[3]) ?? 0))
            switch verb {
            case "add": if old != nil { return line("NOT_STORED") }
            case "replace": if old == nil { return line("NOT_STORED") }
            case "append", "prepend":
                // "They update existing data portions, and ignore new flag and exptime settings."
                guard let old else { return line("NOT_STORED") }
                item = Item(value: verb == "append" ? old.value + block : block + old.value, flags: old.flags, expiration: old.expiration)
            case "cas":
                guard let old else { return line("NOT_FOUND") }
                guard let unique = UInt64(texts[5]), unique != 0, unique == old.cas else { return line("EXISTS") }
            default: break
            }
            store(key, item, in: &state)
            return line("STORED")
        case "delete":
            guard live(words[1], in: &state) != nil else { return line("NOT_FOUND") }
            remove(words[1], in: &state)
            return line("DELETED")
        case "touch":
            guard let time = Int32(texts[2]) else { return line("CLIENT_ERROR invalid exptime argument") }
            guard live(words[1], in: &state) != nil else { return line("NOT_FOUND") }
            state.items[words[1]]?.expiration = expiration(time)
            return line("TOUCHED")
        case "incr", "decr":
            guard let old = live(words[1], in: &state) else { return line("NOT_FOUND") }
            guard let value = UInt64(String(decoding: old.value, as: UTF8.self)), let delta = UInt64(texts[2]) else {
                return line("CLIENT_ERROR cannot increment or decrement non-numeric value")
            }
            let result = verb == "incr" ? value &+ delta : value < delta ? 0 : value - delta
            var item = old
            item.value = Data(String(result).utf8)
            store(words[1], item, in: &state)
            return line(String(result))
        case "flush_all":
            state.items = [:]
            state.order = []
            return line("OK")
        case "verbosity": return line("OK")
        case "stats": return stats(Array(texts.dropFirst()), in: &state)
        case "lru_crawler": return crawler(Array(texts.dropFirst()), in: &state)
        case "mn" where isMeta(1, 6, 0): return line("MN")
        case "me" where isMeta(1, 6, 0) && words.count == 2:
            return line(live(words[1], in: &state) == nil ? "EN" : "ME \(texts[1]) exp=-1 la=3 cas=1 fetch=no cls=1 size=63")
        case "mg" where isMeta(1, 6, 0): return metaGet(words[1], flags: Array(texts.dropFirst(2)), in: &state)
        case "ms" where isMeta(1, 6, 10):
            store(words[1], Item(value: block ?? Data()), in: &state)
            return line("HD")
        default: return line("ERROR")
        }
    }

    /// `VALUE <key> <flags> <bytes> [<cas unique>]\r\n<data block>\r\n`
    private func valueBlock(_ key: Data, withCAS: Bool, in state: inout State) -> Data {
        guard let item = live(key, in: &state) else { return Data() }
        return Data("VALUE ".utf8) + key + Data(" \(item.flags) \(item.value.count)\(withCAS ? " \(item.cas)" : "")\r\n".utf8) + item.value + Data("\r\n".utf8)
    }

    private func metaGet(_ key: Data, flags: [String], in state: inout State) -> Data {
        guard let item = live(key, in: &state) else { return Data("EN\r\n".utf8) }
        // "They are added in order specified by the flags sent."
        let tokens = flags.compactMap { flag -> String? in
            switch flag.first {
            case "c": "c\(item.cas)"
            case "f": "f\(item.flags)"
            case "s": "s\(item.value.count)"
            case "t": "t\(item.expiration.map { $0 - now } ?? -1)"
            case "k": "k\(String(decoding: key, as: UTF8.self))"
            default: nil
            }
        }
        // "HD" since 1.6.10, "OK" before (protocol.txt of 1.6.0).
        let code = flags.contains("v") ? "VA \(item.value.count)" : isMeta(1, 6, 10) ? "HD" : "OK"
        let header = Data(([code] + tokens).joined(separator: " ").utf8) + Data("\r\n".utf8)
        return flags.contains("v") ? header + item.value + Data("\r\n".utf8) : header
    }

    private func stats(_ arguments: [String], in state: inout State) -> Data {
        switch arguments {
        case []: Data("STAT pid 1\r\nSTAT time \(now)\r\nSTAT version \(options.version)\r\nSTAT curr_items \(state.items.count)\r\nEND\r\n".utf8)
        case ["reset"]: Data("RESET\r\n".utf8)
        case ["detail", "on"], ["detail", "off"]: Data("OK\r\n".utf8)
        default: Data("END\r\n".utf8)
        }
    }

    /// The lines end in LF alone, and the crawler writes `END\r\n` at the end (crawler.c, crawler_metadump_eval and _finalize).
    /// Before 1.5.4, `crawler_metadump_mod` has `.finalize = NULL`: nothing marks the end.
    private func crawler(_ arguments: [String], in state: inout State) -> Data {
        guard arguments.count == 2, arguments[0] == "metadump" else { return Data("ERROR\r\n".utf8) }
        if let refusal = options.crawlerRefusal { return Data((refusal + "\r\n").utf8) }
        if state.busyReplies > 0 {
            state.busyReplies -= 1
            return Data("BUSY currently processing crawler request\r\n".utf8)
        }
        guard !state.items.isEmpty else { return Data("NOTSTARTED no items to crawl\r\n".utf8) }
        var dump = Data()
        for key in state.order {
            guard let item = live(key, in: &state) else { continue }
            // "value being URI encoded (ie: %20 for a space)"
            dump += Data("key=".utf8)
            for byte in key {
                if UInt8(ascii: "a")...UInt8(ascii: "z") ~= byte || UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte { dump.append(byte) }
                else { dump += Data(String(format: "%%%02X", byte).utf8) }
            }
            dump += Data(" exp=\(item.expiration ?? -1) la=\(now) cas=\(item.cas) fetch=no cls=1 size=\(item.value.count + key.count + 50) flags=\(item.flags) \n".utf8)
        }
        return isMeta(1, 5, 4) ? dump + Data("END\r\n".utf8) : dump
    }

    // MARK: Items

    /// Section "Expiration times".
    private func expiration(_ time: Int32) -> Int64? {
        if time == 0 { return nil }
        if time < 0 { return now - 1 }
        return time <= 60 * 60 * 24 * 30 ? now + Int64(time) : Int64(time)
    }

    private func live(_ key: Data, in state: inout State) -> Item? {
        guard let item = state.items[key] else { return nil }
        if let expiration = item.expiration, expiration <= now {
            remove(key, in: &state)
            return nil
        }
        return item
    }

    private func store(_ key: Data, _ item: Item, in state: inout State) {
        var item = item
        state.lastCAS += 1
        item.cas = options.hasCAS ? state.lastCAS : 0
        if state.items.updateValue(item, forKey: key) == nil { state.order.append(key) }
    }

    private func remove(_ key: Data, in state: inout State) {
        state.items[key] = nil
        state.order.removeAll { $0 == key }
    }
}
