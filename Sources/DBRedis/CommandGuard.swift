import DBLanguage
import Foundation

/// Decides which commands a session refuses to send.
enum CommandGuard {
    // MARK: Commands that no session can run

    /// Why the command would leave the connection unusable, or `nil`.
    static func takeover(by command: RedisCommand) -> String? {
        switch command.name {
        case "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE", "MONITOR":
            return "\(command.name) keeps the connection busy with messages, so it cannot run here. Use redis-cli."
        case "SYNC", "PSYNC", "REPLCONF":
            return "\(command.name) is for replication between servers and cannot run here."
        case "QUIT", "RESET":
            return "\(command.name) ends the session of this connection. Close the connection instead."
        case "CLIENT" where command.keyword(at: 1) == "REPLY" && command.keyword(at: 2) != "ON":
            return "CLIENT REPLY OFF and SKIP hide the answers of the server, so they cannot run here."
        default:
            return waitsForever(command) ? "\(command.name) would wait forever. Set a timeout greater than zero." : nil
        }
    }

    /// True unless a blocking command has a timeout. Zero blocks for ever; older servers also round down to it.
    private static func waitsForever(_ command: RedisCommand) -> Bool {
        let last = command.arguments.count - 1
        switch command.name {
        case "BLPOP", "BRPOP", "BRPOPLPUSH", "BLMOVE", "BZPOPMIN", "BZPOPMAX": return !isPositive(command, last, unit: 1)
        case "BLMPOP", "BZMPOP": return !isPositive(command, 1, unit: 1)
        case "WAIT", "WAITAOF": return !isPositive(command, last, unit: 1000)
        case "XREAD", "XREADGROUP":
            var index = 1
            while let option = command.keyword(at: index), option != "STREAMS" {
                if option == "BLOCK", !isPositive(command, index + 1, unit: 1000) { return true }
                index += option == "GROUP" ? 3 : option == "COUNT" || option == "BLOCK" ? 2 : 1
            }
            return false
        default: return false
        }
    }

    /// At least one millisecond. `unit` is how many of the command's units make a second.
    private static func isPositive(_ command: RedisCommand, _ index: Int, unit: Double) -> Bool {
        guard index > 0, let text = command.keyword(at: index), let value = Double(text) else { return false }
        return value / unit >= 0.001
    }

    // MARK: Read-only sessions

    /// Why a read-only session must not send the command, or `nil`. The policy of the app decides first; this is a second
    /// layer that also asks the server (D5).
    static func readOnlyRefusal(of command: RedisCommand, server: ServerCommandFlags?) -> String? {
        let refusal = "\(displayName(of: command)) is not allowed in a read-only session."
        let subcommand = command.keyword(at: 1)
        let qualified = subcommand.map { "\(command.name) \($0)" }
        let readsData = dataCommands.contains(command.name) || qualified.map(dataCommands.contains) ?? false
        guard readsData || serverCommands.contains(command.name) || qualified.map(serverCommands.contains) ?? false else { return refusal }
        guard let flags = server?.flags(of: command.name, subcommand: subcommand) else { return nil }
        // Dragonfly does not flag its searches `readonly`, but it does flag `write` whatever changes an index.
        let isTrusted = !readsData || flags.contains("readonly") || command.name.hasPrefix("FT.")
        return flags.contains("write") || !isTrusted ? refusal : nil
    }

    /// Names to ask the server about.
    static let describedCommands = Set((dataCommands.union(serverCommands)).compactMap { $0.split(separator: " ").first.map(String.init) }).sorted()

    /// Read data, and Redis and its modules flag them `readonly`. Add searches (`FT.`) only if they never write.
    private static let dataCommands = words("""
        BITCOUNT BITFIELD_RO BITPOS DBSIZE DIGEST DUMP EXISTS EXPIRETIME GEODIST GEOHASH GEOPOS GEORADIUSBYMEMBER_RO GEORADIUS_RO GEOSEARCH
        GET GETBIT GETRANGE HEXISTS HEXPIRETIME HGET HGETALL HKEYS HLEN HMGET HPEXPIRETIME HPTTL HRANDFIELD HSCAN HSTRLEN HTTL HVALS KEYS LCS
        LINDEX LLEN LOLWUT LPOS LRANGE MGET PEXPIRETIME PFCOUNT PTTL RANDOMKEY SCAN SCARD SDIFF SINTER SINTERCARD SISMEMBER SMEMBERS
        SMISMEMBER SORT_RO SRANDMEMBER SSCAN STRLEN SUBSTR SUNION TTL TYPE XLEN XPENDING XRANGE XREAD XREVRANGE ZCARD ZCOUNT ZDIFF ZINTER
        ZINTERCARD ZLEXCOUNT ZMSCORE ZRANDMEMBER ZRANGE ZRANGEBYLEX ZRANGEBYSCORE ZRANK ZREVRANGE ZREVRANGEBYLEX ZREVRANGEBYSCORE
        ZREVRANK ZSCAN ZSCORE ZUNION
        JSON.ARRINDEX JSON.ARRLEN JSON.GET JSON.MGET JSON.OBJKEYS JSON.OBJLEN JSON.RESP JSON.STRLEN JSON.TYPE
        FT._LIST FT.AGGREGATE FT.DICTDUMP FT.EXPLAIN FT.EXPLAINCLI FT.HYBRID FT.INFO FT.SEARCH FT.SPELLCHECK FT.SYNDUMP FT.TAGVALS
        TS.GET TS.INFO TS.MGET TS.MRANGE TS.MREVRANGE TS.QUERYINDEX TS.RANGE TS.REVRANGE
        BF.CARD BF.EXISTS BF.INFO BF.MEXISTS CF.COUNT CF.EXISTS CF.INFO CF.MEXISTS CMS.INFO CMS.QUERY TOPK.INFO TOPK.LIST TOPK.QUERY
        TDIGEST.BYRANK TDIGEST.BYREVRANK TDIGEST.CDF TDIGEST.INFO TDIGEST.MAX TDIGEST.MIN TDIGEST.QUANTILE TDIGEST.RANK TDIGEST.REVRANK
        TDIGEST.TRIMMED_MEAN VCARD VDIM VEMB VGETATTR VINFO VISMEMBER VLINKS VRANDMEMBER VRANGE VSIM
        """).union(subcommands([
            "MEMORY": "USAGE", "OBJECT": "ENCODING FREQ IDLETIME REFCOUNT", "XINFO": "CONSUMERS GROUPS STREAM",
        ]))

    /// Describe the server. Redis does not flag them `readonly`.
    private static let serverCommands = words("COMMAND ECHO INFO LASTSAVE PING ROLE TIME").union(subcommands([
        "CLIENT": "GETNAME GETREDIR HELP ID INFO LIST TRACKINGINFO",
        "CLUSTER": "COUNT-FAILURE-REPORTS COUNTKEYSINSLOT GETKEYSINSLOT HELP INFO KEYSLOT LINKS MYID MYSHARDID NODES REPLICAS SHARDS SLAVES SLOTS",
        "LATENCY": "DOCTOR GRAPH HELP HISTOGRAM HISTORY LATEST",
        "MEMORY": "DOCTOR HELP MALLOC-STATS STATS",
        "MODULE": "HELP LIST",
        "OBJECT": "HELP",
        "PUBSUB": "CHANNELS HELP NUMPAT NUMSUB SHARDCHANNELS SHARDNUMSUB",
        "SLOWLOG": "GET HELP LEN",
        "XINFO": "HELP",
    ]))

    private static func words(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }
    private static func subcommands(_ list: [String: String]) -> Set<String> {
        Set(list.flatMap { name, subcommands in words(subcommands).map { "\(name) \($0)" } })
    }

    private static func displayName(of command: RedisCommand) -> String {
        guard command.name.utf8.count <= 32, command.name.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return "This command" }
        return command.name
    }
}
