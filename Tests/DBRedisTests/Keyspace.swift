import Darwin
import Foundation

/// The data and the commands of `FakeRedis`, from the command reference. Covers what the client uses and little else.
struct Keyspace: Sendable {
    enum Value: Sendable, Equatable {
        case string(Data)
        case hash([(field: Data, value: Data)])
        case list([Data])
        case set([Data])
        case zset([(member: Data, score: String)])
        case stream([(id: String, fields: [Data])])
        /// A type of a module: its name in `TYPE` and what `JSON.GET` returns.
        case module(String, String)

        var typeName: String {
            switch self {
            case .string: "string"
            case .hash: "hash"
            case .list: "list"
            case .set: "set"
            case .zset: "zset"
            case .stream: "stream"
            case .module(let name, _): name
            }
        }

        /// Tuples are not `Equatable`, and the description of a `Data` only has its length.
        static func == (left: Value, right: Value) -> Bool {
            switch (left, right) {
            case (.string(let left), .string(let right)): left == right
            case (.hash(let left), .hash(let right)): left.elementsEqual(right, by: ==)
            case (.list(let left), .list(let right)), (.set(let left), .set(let right)): left == right
            case (.zset(let left), .zset(let right)): left.elementsEqual(right, by: ==)
            case (.stream(let left), .stream(let right)): left.elementsEqual(right, by: ==)
            case (.module(let left, let text), .module(let right, let other)): left == right && text == other
            default: false
            }
        }
    }

    struct Entry: Sendable, Equatable {
        var value: Value
        /// Milliseconds since 1970.
        var expiresAt: Int?
        var fieldExpirations: [Data: Int] = [:]
    }

    /// What the server keeps for each connection.
    struct Client: Sendable {
        var isLoggedIn: Bool
        var protocolVersion = 2
        var database = 0
        var queue: [[Data]]?
        var hasQueueError = false
        var watched: [Data: Entry?] = [:]
    }

    var databases: [Int: [Data: Entry]] = [:]
    static var now: Int { Int(Date().timeIntervalSince1970 * 1000) }

    subscript(_ key: String, database: Int = 0) -> Entry? {
        get { databases[database]?[Data(key.utf8)] }
        set { databases[database, default: [:]][Data(key.utf8)] = newValue }
    }

    mutating func put(_ key: String, _ value: Value, ttl milliseconds: Int? = nil, in database: Int = 0) {
        self[key, database] = Entry(value: value, expiresAt: milliseconds.map { Self.now + $0 })
    }

    // MARK: Running

    mutating func run(_ command: [Data], setup: FakeRedis.Setup, client: inout Client) -> Wire {
        let name = text(command[0]).uppercased()
        if let refusal = refusal(of: name, command, setup, client) {
            client.hasQueueError = client.queue != nil
            return refusal
        }
        if client.queue != nil, !["EXEC", "DISCARD", "MULTI", "WATCH"].contains(name) {
            client.queue?.append(command)
            return .simple("QUEUED")
        }
        return connectionCommand(name, command, setup, &client) ?? dataCommand(name, command, setup, client.database)
    }

    private func refusal(of name: String, _ command: [Data], _ setup: FakeRedis.Setup, _ client: Client) -> Wire? {
        let since = ["HELLO": 600, "UNLINK": 400, "MEMORY": 400, "HPEXPIRETIME": 704, "HPEXPIREAT": 704, "COMMAND": 208, "SCAN": 208, "PEXPIRETIME": 700]
        if !Self.known.contains(name) || setup.missing.contains(name) || setup.number < since[name] ?? 0 {
            // The text of Redis 5 and later, which repeats the arguments.
            let arguments = command.dropFirst().map { "'\(text($0))' " }.joined()
            return .error("ERR unknown command '\(text(command[0]))', with args beginning with: \(arguments)")
        }
        if !client.isLoggedIn, name != "AUTH", name != "HELLO" { return .error("NOAUTH Authentication required.") }
        if setup.forbidden.contains(name) {
            return .error("NOPERM User default has no permissions to run the '\(name.lowercased())' command")
        }
        if let prefix = setup.forbiddenPrefix, let key = keyArgument(of: name, command), text(key).hasPrefix(prefix) {
            return .error("NOPERM No permissions to access a key")
        }
        // Before looking at the rest of the command.
        if let prefix = setup.movedPrefix, let key = keyArgument(of: name, command), text(key).hasPrefix(prefix) { return .error("MOVED 3999 10.0.0.7:6381") }
        if name == "RESTORE", let maximum = setup.maximumKeys, databases[client.database]?.count ?? 0 >= maximum {
            return .error("OOM command not allowed when used memory > 'maxmemory'.")
        }
        return nil
    }

    private func keyArgument(of name: String, _ command: [Data]) -> Data? {
        switch name {
        case "DUMP", "RESTORE", "TYPE", "PTTL", "PEXPIRETIME": command.count > 1 ? command[1] : nil
        case "MEMORY": command.last
        default: nil
        }
    }

    private static let known: Set<String> = [
        "HELLO", "AUTH", "SELECT", "CLIENT", "COMMAND", "INFO", "CONFIG", "PING", "ECHO", "MULTI", "EXEC", "DISCARD", "WATCH", "UNWATCH",
        "GET", "SET", "GETRANGE", "STRLEN", "INCR", "MGET", "DEL", "UNLINK", "EXISTS", "TYPE", "PTTL", "PEXPIRE", "PERSIST", "RENAMENX",
        "SCAN", "MEMORY", "OBJECT", "HSET", "HDEL", "HGETALL", "HLEN", "HSCAN", "HPEXPIRETIME", "HPEXPIREAT", "LLEN", "LRANGE", "SCARD",
        "SSCAN", "SMEMBERS", "ZCARD", "ZRANGE", "XLEN", "XRANGE", "JSON.GET", "BLPOP",
        "DUMP", "RESTORE", "PEXPIRETIME", "TIME", "DBSIZE",
    ]

    // MARK: Connection commands

    private mutating func connectionCommand(_ name: String, _ command: [Data], _ setup: FakeRedis.Setup, _ client: inout Client) -> Wire? {
        // No argument of these commands is long, but the ones of the others may be.
        let words = command.map { text($0.prefix(1000)) }
        switch name {
        case "HELLO":
            guard words.count == 1 || ["2", "3"].contains(words[1]) else { return .error("NOPROTO unsupported protocol version") }
            if words.count >= 5, words[2].uppercased() == "AUTH" {
                guard isLogin(words[3], words[4], setup) else { return Self.wrongPassword }
                client.isLoggedIn = true
            }
            guard client.isLoggedIn else {
                return .error("NOAUTH HELLO must be called with the client already authenticated, otherwise the HELLO <proto> AUTH <user> <pass> option can be used to authenticate the client and select the RESP protocol version at the same time")
            }
            if words.count > 1 { client.protocolVersion = Int(words[1]) ?? 2 }
            return .map([(.text("server"), .text("redis")), (.text("version"), .text(setup.version)),
                         (.text("proto"), .integer(client.protocolVersion)), (.text("id"), .integer(10)), (.text("mode"), .text(setup.mode)),
                         (.text("role"), .text("master")), (.text("modules"), .array([]))])
        case "AUTH":
            if words.count > 2, setup.number < 600 { return .error("ERR wrong number of arguments for 'auth' command") }
            if words.count == 2, setup.password == nil { return .error("ERR Client sent AUTH, but no password is set") }
            guard isLogin(words.count > 2 ? words[1] : "default", words[words.count - 1], setup) else {
                return setup.number < 600 ? .error("ERR invalid password") : Self.wrongPassword
            }
            client.isLoggedIn = true
            return .ok
        case "SELECT":
            guard let number = Int(words[1]) else { return .error("ERR value is not an integer or out of range") }
            guard (0..<(setup.databases ?? 16)).contains(number) else { return .error("ERR DB index is out of range") }
            client.database = number
            return .ok
        case "CLIENT": return .ok
        case "PING": return .simple("PONG")
        case "TIME":
            let time = Self.now + setup.clockOffset
            return .array([.text(String(time / 1000)), .text(String(time % 1000 * 1000))])
        case "DBSIZE": return .integer(databases[client.database]?.count ?? 0)
        case "INFO":
            var report = "# Server\r\nredis_version:\(setup.version)\r\nredis_mode:\(setup.mode)\r\nos:Linux 6.1 x86_64\r\n\(setup.extraInfo)"
            if words.count > 1, words[1] == "keyspace" {
                report = "# Keyspace\r\n" + databases.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
                    .map { "db\($0.key):keys=\($0.value.count),expires=0,avg_ttl=0\r\n" }.joined()
            }
            return .verbatim(report)
        case "CONFIG":
            guard let databases = setup.databases else { return .error("NOPERM User default has no permissions to run the 'config|get' command") }
            return .map([(.text("databases"), .text(String(databases)))])
        case "COMMAND": return .array(command.dropFirst(2).map { describe(text($0), setup) })
        case "MULTI":
            guard client.queue == nil else { return .error("ERR MULTI calls can not be nested") }
            client.queue = []
            return .ok
        case "DISCARD":
            guard client.queue != nil else { return .error("ERR DISCARD without MULTI") }
            (client.queue, client.watched, client.hasQueueError) = (nil, [:], false)
            return .ok
        case "WATCH":
            guard client.queue == nil else { return .error("ERR WATCH inside MULTI is not allowed") }
            for key in command.dropFirst() { client.watched[key] = .some(databases[client.database]?[key]) }
            return .ok
        case "UNWATCH":
            client.watched = [:]
            return .ok
        case "EXEC":
            guard let queue = client.queue else { return .error("ERR EXEC without MULTI") }
            let isDirty = client.watched.contains { key, old in
                let entry = databases[client.database]?[key]
                // "In Redis versions before 6.0.9, an expired key would not cause a transaction to be aborted."
                return entry?.expiresAt.map { $0 <= Self.now } == true ? setup.number > 600 : entry != old
            }
            let hasError = client.hasQueueError
            (client.queue, client.watched, client.hasQueueError) = (nil, [:], false)
            if hasError { return .error("EXECABORT Transaction discarded because of previous errors.") }
            if isDirty { return .nullArray }
            return .array(queue.map { run($0, setup: setup, client: &client) })
        default: return nil
        }
    }

    private static let wrongPassword = Wire.error("WRONGPASS invalid username-password pair or user is disabled.")

    private func isLogin(_ username: String, _ password: String, _ setup: FakeRedis.Setup) -> Bool {
        username == "default" ? setup.password == nil || setup.password == password : setup.users[username] == password
    }

    /// "If you request details about non-existing commands, their return position will be nil." Since Redis 7, commands with
    /// subcommands carry the flags on those.
    private func describe(_ name: String, _ setup: FakeRedis.Setup) -> Wire {
        func entry(_ name: String, _ flags: [String], _ subcommands: [Wire] = []) -> Wire {
            let flags = setup.flags[name] ?? flags
            let start: [Wire] = [.text(name), .integer(-2), .set(flags.map { .simple($0) }), .integer(1), .integer(1), .integer(1)]
            return .array(setup.number >= 700 ? start + [.set([.simple("@read")]), .array([]), .array([]), .array(subcommands)] : start)
        }
        switch name {
        case "get", "hgetall", "ttl", "type", "scan", "dbsize", "zrange", "lrange", "mget": return entry(name, ["readonly", "fast"])
        case "touch", "del", "set": return entry(name, ["write"])
        case "ping", "info", "echo", "select": return entry(name, ["loading", "stale", "fast"])
        case "object" where setup.number >= 700: return entry(name, [], [entry("object|encoding", ["readonly"]), entry("object|help", ["loading"])])
        case "object": return entry(name, ["readonly", "random"])
        default: return setup.flags[name].map { entry(name, $0) } ?? .nullArray
        }
    }

    func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
}
