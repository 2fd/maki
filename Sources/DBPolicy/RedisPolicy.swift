import DBCore
import DBLanguage

/// Commands are allowed by name and subcommand (RO-5). Arguments reach the server as separate values, so they cannot start
/// another command.
enum RedisPolicy {
    static func assess(_ text: String) -> (findings: Findings, count: Int) {
        var findings = Findings()
        do {
            let commands = try RedisCommandParser.parse(text)
            for command in commands { check(command, &findings) }
            return (findings, commands.count)
        } catch {
            findings.refuseUnreadable(error)
            return (findings, StatementSplitter.split(text, language: .redis).count)
        }
    }

    private static func check(_ command: RedisCommand, _ findings: inout Findings) {
        let name = command.name
        if isRead(command) {
            if name == "KEYS" { findings.warn(.caution, "KEYS reads every key and blocks the server while it runs.") }
            // Redis calls it a read, but this changes the bytes of the key, here and in the replicas. With several keys it stores nothing.
            if name == "PFCOUNT", command.arguments.count == 2 {
                findings.warn(.info, "PFCOUNT can store the count in the key, to answer faster the next time.")
            }
            return
        }
        let subcommand = command.keyword(at: 1) ?? ""
        if let message = destructive[name] ?? destructive["\(name) \(subcommand)"] {
            findings.refuseEffect(message, kind: writes.contains(name) ? .write : .administration, isDestructive: true)
        } else if name == "SORT" {
            findings.refuseEffect("SORT can store its result. To read, use SORT_RO (Redis 7 or later) or read the key without sorting.", kind: .write)
        } else if name == "XREAD" {
            findings.refuseEffect("XREAD waits for data, or its options are not known.", kind: .unknown)
        } else if writes.contains(name) {
            findings.refuseEffect("\(name) can write data.", kind: .write, action: onlyAdds(command) ? .update : .delete)
        } else if scripts.contains(name) {
            findings.refuseEffect("\(name) runs a script that cannot be checked.", kind: .unknown)
        } else if administration.contains(name) || reads[name] != nil {
            // Containers such as CONFIG and CLIENT: the subcommand may be a secret typed in the wrong place, so it is not shown.
            findings.refuseEffect("This use of \(name) can change the server or the connection.", kind: .administration)
        } else {
            findings.refuseEffect("“\(printable(name))” is not a command this app recognizes.", kind: .unknown)
        }
    }

    // MARK: Reads

    private static func isRead(_ command: RedisCommand) -> Bool {
        guard let subcommands = reads[command.name] else { return false }
        if command.name == "XREAD" { return isPlainStreamRead(command) }
        guard !subcommands.isEmpty else { return true }
        guard let subcommand = command.keyword(at: 1) else { return command.name == "COMMAND" }
        return subcommands.contains(subcommand)
    }

    /// `XREAD [COUNT n] STREAMS key… id…`: `BLOCK` can wait forever. Keys come after `STREAMS`, so one can be named `BLOCK`.
    private static func isPlainStreamRead(_ command: RedisCommand) -> Bool {
        var index = 1
        while let option = command.keyword(at: index) {
            switch option {
            case "STREAMS": return true
            case "COUNT": index += 2
            default: return false
            }
        }
        return false
    }

    /// Commands that only read, with the subcommands allowed. An empty set means that the command has none.
    private static let reads: [String: Set<String>] = {
        var reads = Dictionary(uniqueKeysWithValues: words("""
            GET MGET STRLEN GETRANGE SUBSTR LCS DIGEST EXISTS TYPE TTL PTTL EXPIRETIME PEXPIRETIME KEYS SCAN RANDOMKEY DBSIZE DUMP SORT_RO
            HGET HMGET HGETALL HKEYS HVALS HLEN HEXISTS HSTRLEN HSCAN HRANDFIELD HTTL HPTTL HEXPIRETIME HPEXPIRETIME
            LRANGE LLEN LINDEX LPOS SMEMBERS SISMEMBER SMISMEMBER SCARD SRANDMEMBER SINTER SINTERCARD SUNION SDIFF SSCAN
            ZRANGE ZREVRANGE ZRANGEBYSCORE ZREVRANGEBYSCORE ZRANGEBYLEX ZREVRANGEBYLEX ZCARD ZCOUNT ZLEXCOUNT ZRANK ZREVRANK ZSCORE ZMSCORE
            ZRANDMEMBER ZDIFF ZINTER ZINTERCARD ZUNION ZSCAN
            BITCOUNT BITPOS GETBIT BITFIELD_RO PFCOUNT GEOPOS GEODIST GEOHASH GEOSEARCH GEORADIUS_RO GEORADIUSBYMEMBER_RO
            XRANGE XREVRANGE XLEN XPENDING XREAD INFO TIME PING ECHO LASTSAVE ROLE LOLWUT
            JSON.GET JSON.MGET JSON.TYPE JSON.STRLEN JSON.ARRLEN JSON.ARRINDEX JSON.OBJKEYS JSON.OBJLEN JSON.RESP
            FT.SEARCH FT.AGGREGATE FT.HYBRID FT.INFO FT._LIST FT.EXPLAIN FT.EXPLAINCLI FT.TAGVALS FT.SPELLCHECK FT.SYNDUMP FT.DICTDUMP
            TS.GET TS.MGET TS.RANGE TS.REVRANGE TS.MRANGE TS.MREVRANGE TS.INFO TS.QUERYINDEX
            BF.EXISTS BF.MEXISTS BF.INFO BF.CARD CF.EXISTS CF.MEXISTS CF.COUNT CF.INFO CMS.QUERY CMS.INFO TOPK.QUERY TOPK.LIST TOPK.INFO
            TDIGEST.QUANTILE TDIGEST.CDF TDIGEST.RANK TDIGEST.REVRANK TDIGEST.BYRANK TDIGEST.BYREVRANK TDIGEST.MIN TDIGEST.MAX TDIGEST.INFO
            TDIGEST.TRIMMED_MEAN VSIM VCARD VDIM VEMB VGETATTR VINFO VISMEMBER VLINKS VRANDMEMBER VRANGE
            """).map { ($0, Set<String>()) })
        reads["OBJECT"] = ["ENCODING", "FREQ", "IDLETIME", "REFCOUNT", "HELP"]
        reads["MEMORY"] = ["USAGE", "STATS", "DOCTOR", "MALLOC-STATS", "HELP"]
        reads["XINFO"] = ["STREAM", "GROUPS", "CONSUMERS", "HELP"]
        reads["COMMAND"] = ["COUNT", "DOCS", "INFO", "LIST", "GETKEYS", "GETKEYSANDFLAGS", "HELP"]
        reads["CLIENT"] = ["ID", "INFO", "LIST", "GETNAME", "GETREDIR", "TRACKINGINFO", "HELP"]
        reads["CLUSTER"] = ["INFO", "NODES", "SLOTS", "SHARDS", "KEYSLOT", "COUNTKEYSINSLOT", "GETKEYSINSLOT", "MYID", "MYSHARDID", "LINKS",
                            "REPLICAS", "SLAVES", "COUNT-FAILURE-REPORTS", "HELP"]
        reads["LATENCY"] = ["LATEST", "HISTORY", "DOCTOR", "GRAPH", "HISTOGRAM", "HELP"]
        reads["SLOWLOG"] = ["GET", "LEN", "HELP"]
        reads["PUBSUB"] = ["CHANNELS", "NUMSUB", "NUMPAT", "SHARDCHANNELS", "SHARDNUMSUB", "HELP"]
        reads["MODULE"] = ["LIST", "HELP"]
        return reads
    }()

    // MARK: Changes that delete nothing

    /// They add something, or change a value that somebody names. The other writes can remove a key or a part of it, also by its expiration or because
    /// the result that they store is empty.
    private static let updates = words("""
        SET SETNX SETEX PSETEX SETRANGE SETBIT MSET MSETNX MSETEX APPEND GETSET INCR INCRBY INCRBYFLOAT DECR DECRBY PERSIST TOUCH RENAMENX COPY BITFIELD
        HSET HSETNX HSETEX HMSET HINCRBY HINCRBYFLOAT HPERSIST LPUSH LPUSHX RPUSH RPUSHX LINSERT LSET SADD ZADD ZINCRBY PFADD PFMERGE GEOADD XADD
        PUBLISH SPUBLISH JSON.SET JSON.MSET JSON.TOGGLE JSON.NUMINCRBY JSON.NUMMULTBY JSON.STRAPPEND JSON.ARRAPPEND JSON.ARRINSERT
        TS.ADD TS.MADD TS.INCRBY TS.DECRBY BF.ADD BF.MADD BF.INSERT BF.RESERVE CF.ADD CF.ADDNX CF.INSERT CF.INSERTNX CF.RESERVE CMS.INCRBY CMS.INITBYDIM
        CMS.INITBYPROB TOPK.ADD TOPK.INCRBY TOPK.RESERVE TDIGEST.ADD TDIGEST.CREATE VADD VSETATTR
        """)

    private static func onlyAdds(_ command: RedisCommand) -> Bool {
        guard updates.contains(command.name) else { return false }
        // `XADD key [NOMKSTREAM] MAXLEN 1000 * …` takes the oldest entries out.
        guard command.name == "XADD" else { return true }
        return !command.arguments.indices.contains { command.keyword(at: $0).map(["MAXLEN", "MINID"].contains) ?? false }
    }

    // MARK: Everything else, to explain the refusal and to warn where writes are allowed

    private static let destructive = [
        "FLUSHALL": "Deletes every key of every database.",
        "FLUSHDB": "Deletes every key of the database.",
        "SWAPDB": "Swaps two databases for every client.",
        "SHUTDOWN": "Stops the server.",
        "REPLICAOF": "Makes the server a replica, which replaces its data.",
        "SLAVEOF": "Makes the server a replica, which replaces its data.",
        "CLUSTER RESET": "Resets the cluster node, which can delete its data.",
        "CLUSTER FLUSHSLOTS": "Removes every slot from the cluster node.",
        "DEBUG FLUSHALL": "Deletes every key of every database.",
        "DEBUG RELOAD": "Reloads the data from disk.",
        "SCRIPT FLUSH": "Deletes every cached script.",
        "FUNCTION FLUSH": "Deletes every function.",
        "FUNCTION DELETE": "Deletes a library of functions.",
        "FT.DROPINDEX": "Drops a search index and can delete its documents.",
        "FT.DROP": "Drops a search index and its documents.",
    ]

    private static let writes = words("""
        FLUSHALL FLUSHDB SWAPDB SET SETNX SETEX PSETEX SETRANGE SETBIT MSET MSETNX MSETEX APPEND GETSET GETDEL GETEX INCR INCRBY INCRBYFLOAT DECR
        DECRBY DEL DELEX UNLINK EXPIRE PEXPIRE EXPIREAT PEXPIREAT PERSIST TOUCH RENAME RENAMENX MOVE COPY RESTORE RESTORE-ASKING MIGRATE SORT BITOP BITFIELD
        HSET HSETNX HSETEX HMSET HDEL HGETDEL HGETEX HINCRBY HINCRBYFLOAT HEXPIRE HPEXPIRE HEXPIREAT HPEXPIREAT HPERSIST
        LPUSH LPUSHX RPUSH RPUSHX LPOP RPOP LMPOP LMOVE RPOPLPUSH LINSERT LSET LREM LTRIM BLPOP BRPOP BLMPOP BLMOVE BRPOPLPUSH
        SADD SREM SPOP SMOVE SINTERSTORE SUNIONSTORE SDIFFSTORE
        ZADD ZINCRBY ZREM ZREMRANGEBYLEX ZREMRANGEBYRANK ZREMRANGEBYSCORE ZPOPMIN ZPOPMAX ZMPOP BZPOPMIN BZPOPMAX BZMPOP ZRANGESTORE ZDIFFSTORE
        ZINTERSTORE ZUNIONSTORE PFADD PFMERGE GEOADD GEOSEARCHSTORE GEORADIUS GEORADIUSBYMEMBER
        XADD XDEL XDELEX XTRIM XACK XACKDEL XCLAIM XAUTOCLAIM XGROUP XREADGROUP XSETID PUBLISH SPUBLISH
        JSON.SET JSON.MSET JSON.MERGE JSON.DEL JSON.FORGET JSON.CLEAR JSON.TOGGLE JSON.NUMINCRBY JSON.NUMMULTBY JSON.STRAPPEND JSON.ARRAPPEND
        JSON.ARRINSERT JSON.ARRPOP JSON.ARRTRIM FT.CREATE FT.ALTER FT.DROPINDEX FT.DROP FT.ALIASADD FT.ALIASDEL FT.ALIASUPDATE FT.DICTADD FT.DICTDEL
        FT.SUGADD FT.SUGDEL FT.SYNUPDATE TS.ADD TS.MADD TS.CREATE TS.ALTER TS.DEL TS.INCRBY TS.DECRBY TS.CREATERULE TS.DELETERULE
        BF.ADD BF.MADD BF.INSERT BF.RESERVE BF.LOADCHUNK CF.ADD CF.ADDNX CF.INSERT CF.INSERTNX CF.DEL CF.RESERVE CF.LOADCHUNK CMS.INCRBY CMS.INITBYDIM
        CMS.INITBYPROB CMS.MERGE TOPK.ADD TOPK.INCRBY TOPK.RESERVE TDIGEST.ADD TDIGEST.CREATE TDIGEST.MERGE TDIGEST.RESET VADD VREM VSETATTR
        """)

    private static let scripts = words("EVAL EVAL_RO EVALSHA EVALSHA_RO FCALL FCALL_RO")

    private static let administration = words("""
        ACL ASKING AUTH BGREWRITEAOF BGSAVE CLIENT CLUSTER COMMANDLOG CONFIG DEBUG DISCARD EXEC FAILOVER FT.CONFIG FT.CURSOR FUNCTION HELLO LATENCY
        MEMORY MODULE MONITOR MULTI PFDEBUG PFSELFTEST PSUBSCRIBE PSYNC PUNSUBSCRIBE QUIT READONLY READWRITE REPLCONF REPLICAOF RESET SAVE SCRIPT
        SELECT SHUTDOWN SLAVEOF SLOWLOG SSUBSCRIBE SUBSCRIBE SUNSUBSCRIBE SYNC UNSUBSCRIBE UNWATCH WAIT WAITAOF WATCH
        """)
}
