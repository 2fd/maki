import DBCore
import DBLanguage
import Foundation

/// Answers commands about the keys of one database. Those that need more than reading a key get a sample answer, with a notice.
struct DemoConsole: Sendable {
    let keyspace: DemoKeyspace
    let isReadOnly: Bool

    static let readOnly = DBError.unsupported("This session is read-only.")
    private static let sampleNotice = "Demo data: this is a sample result. The command was not evaluated."

    /// Commands that show a whole key, with the type they need.
    private static let keyCommands: [String: KeyType] = [
        "get": .string, "gets": .string, "hgetall": .hash, "lrange": .list, "smembers": .set, "zrange": .sortedSet, "xrange": .stream,
    ]
    private static let otherReads: Set = ["info", "scan", "exists", "strlen", "hlen", "llen", "scard", "zcard", "zscore", "xlen", "object", "memory", "stats", "version"]

    func run(_ text: String) throws -> [ResultSet] {
        let commands = try Self.commands(in: text, engine: keyspace.engine)
        guard !isReadOnly || commands.count <= 1 else { throw DBError.unsupported("A read-only session runs one command at a time.") }
        return try commands.map(run)
    }

    /// One for each line that is not empty.
    private static func commands(in text: String, engine: Engine) throws -> [[Data]] {
        if engine == .redis { return try RedisCommandParser.parse(text).map(\.arguments) }
        return text.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace).map { Data($0.utf8) } }.filter { !$0.isEmpty }
    }

    private func run(_ arguments: [Data]) throws -> ResultSet {
        let command = arguments[0].readable.lowercased(), key = arguments.count > 1 ? arguments[1] : nil
        if let type = Self.keyCommands[command] {
            guard let key else { throw Self.missingArguments(of: command) }
            guard let value = keyspace.entries[key]?.value else { return type == .string ? Self.single(.null) : ResultSet() }
            guard value.type == type else { throw DemoKeyspace.wrongType }
            return value.content
        }
        switch command {
        case "ping": return Self.single(.text("PONG"))
        case "dbsize": return Self.single(.int(Int64(keyspace.entries.count)))
        case "type": return Self.single(.text(key.flatMap { keyspace.entries[$0]?.value.type.rawValue } ?? "none"))
        case "ttl":
            guard let entry = key.flatMap({ keyspace.entries[$0] }) else { return Self.single(.int(-2)) }
            return Self.single(.int(entry.ttl?.components.seconds ?? -1))
        case "hget":
            guard let key, arguments.count == 3 else { throw Self.missingArguments(of: command) }
            return Self.single(try keyspace.hash(at: key)?.first { $0.field == arguments[2] }?.value.cell ?? .null)
        case "stats" where keyspace.engine == .memcached:
            guard let content = DemoStatistics(keyspace: keyspace).content(of: key?.readable.lowercased()) else { return try sample(command) }
            return content
        default: return try sample(command)
        }
    }

    private func sample(_ command: String) throws -> ResultSet {
        guard !Self.otherReads.contains(command) else {
            var result = Self.single(.text("OK"))
            result.notices = [Self.sampleNotice]
            return result
        }
        guard !isReadOnly else { throw Self.readOnly }
        return ResultSet(commandTag: "OK", notices: ["Demo data: the command was accepted but nothing changed."])
    }

    private static func single(_ value: DBValue) -> ResultSet {
        ResultSet(columns: [ResultColumn(name: "result", typeName: value.isNumeric ? "integer" : "string", kind: value.isNumeric ? .integer : .text)], rows: [[value]])
    }

    private static func missingArguments(of command: String) -> DBError {
        DBError.server(ServerError(message: "wrong number of arguments for '\(command)' command", code: "ERR"))
    }
}
