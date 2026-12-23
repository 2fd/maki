import DBCore
import Testing

@Suite struct RedisCorpusTests {
    @Test(arguments: [
        "GET a", "get a", "\"GET\" a", "MGET a b c", "GETRANGE a 0 -1", "EXISTS a", "TYPE a", "TTL a", "SCAN 0 MATCH user:* COUNT 100", "DBSIZE",
        "HGETALL h", "HSCAN h 0", "LRANGE l 0 -1", "SMEMBERS s", "SINTER a b", "ZRANGE z 0 -1 WITHSCORES", "ZRANGEBYSCORE z -inf +inf",
        "XRANGE s - +", "XREAD COUNT 5 STREAMS s 0", "xread streams block 0", "XPENDING s g", "XINFO STREAM s", "BITFIELD_RO b GET u8 0",
        "GEOSEARCH g FROMMEMBER m BYRADIUS 1 km", "SORT_RO l BY w_* GET #", "OBJECT ENCODING a", "OBJECT freq a", "OBJECT IDLETIME a", "MEMORY USAGE a",
        "INFO", "INFO keyspace", "TIME", "PING", "ECHO \"FLUSHALL\"", "CLIENT LIST", "CLIENT ID", "CLUSTER INFO", "COMMAND", "COMMAND COUNT",
        "SLOWLOG GET 10", "LATENCY LATEST", "PUBSUB CHANNELS", "GET \"a\\r\\nFLUSHALL\"", "GET FLUSHALL", "GET ''", "DUMP a", "JSON.GET a $", "FT.SEARCH i x",
        "\n\n GET a \n\n",
    ])
    func allows(_ text: String) { expectAllowed(text, .redis) }

    @Test(arguments: [
        Refusal("SET a 1", "SET can write"), Refusal("DEL a", "DEL can write"), Refusal("UNLINK a", "write"), Refusal("EXPIRE a 1", "write"),
        Refusal("GETEX a", "GETEX can write"), Refusal("GETDEL a", "GETDEL can write"), Refusal("GETSET a b", "write"), Refusal("HGETDEL h FIELDS 1 a", "write"),
        Refusal("INCR a", "write"), Refusal("LPOP l", "write"), Refusal("SPOP s", "write"), Refusal("ZPOPMIN z", "write"), Refusal("XADD s * a 1", "write"),
        Refusal("XREADGROUP GROUP g c STREAMS s >", "write"), Refusal("XGROUP DESTROY s g", "write"), Refusal("SINTERSTORE d a b", "write"),
        Refusal("BITFIELD b SET u8 0 1", "write"), Refusal("GEORADIUS g 1 1 1 km STORE d", "write"), Refusal("COPY a b", "write"),
        Refusal("SORT l", "SORT_RO"), Refusal("SORT l STORE d", "SORT_RO"), Refusal("sort l limit 0 1", "SORT_RO"),
        Refusal("XREAD BLOCK 0 STREAMS s $", "waits for data"), Refusal("XREAD COUNT 1 block 0 STREAMS s $", "waits for data"), Refusal("XREAD", "waits"),
        Refusal("BLPOP l 0", "write"), Refusal("BRPOPLPUSH a b 0", "write"), Refusal("WAIT 1 0", "WAIT"), Refusal("SUBSCRIBE c", "SUBSCRIBE"),
        Refusal("MONITOR", "MONITOR"), Refusal("PUBLISH c x", "PUBLISH"),
        Refusal("FLUSHALL", "every key"), Refusal("fLuShDb async", "every key"), Refusal("SWAPDB 0 1", "Swaps"), Refusal("SHUTDOWN NOSAVE", "Stops"),
        Refusal("REPLICAOF evil 6379", "replica"), Refusal("SLAVEOF evil 6379", "replica"), Refusal("MIGRATE h 6379 a 0 1", "write"),
        Refusal("EVAL \"return redis.call('FLUSHALL')\" 0", "script"), Refusal("EVAL_RO x 0", "script"), Refusal("EVALSHA x 0", "script"),
        Refusal("FCALL f 0", "script"), Refusal("FCALL_RO f 0", "script"), Refusal("SCRIPT LOAD x", "SCRIPT"), Refusal("SCRIPT FLUSH", "script"),
        Refusal("FUNCTION LOAD x", "FUNCTION"), Refusal("CONFIG GET requirepass", "CONFIG"), Refusal("CONFIG SET dir /", "CONFIG"),
        Refusal("ACL LIST", "ACL"), Refusal("DEBUG SLEEP 5", "DEBUG"), Refusal("CLIENT KILL 1", "CLIENT"), Refusal("CLIENT PAUSE 100", "CLIENT"),
        Refusal("CLIENT", "CLIENT"), Refusal("CLIENT SETNAME a", "CLIENT"), Refusal("MEMORY PURGE", "MEMORY"), Refusal("SLOWLOG RESET", "SLOWLOG"),
        Refusal("LATENCY RESET", "LATENCY"), Refusal("CLUSTER RESET", "node"), Refusal("CLUSTER FAILOVER", "CLUSTER"), Refusal("MODULE LOAD x", "MODULE"),
        Refusal("OBJECT", "OBJECT"), Refusal("SELECT 1", "SELECT"), Refusal("AUTH secret", "AUTH"), Refusal("HELLO 3", "HELLO"), Refusal("MULTI", "MULTI"),
        Refusal("EXEC", "EXEC"), Refusal("BGSAVE", "BGSAVE"), Refusal("TOUCH a", "write"),
        Refusal("FOO a", "recognizes"), Refusal("\"GET a\"", "recognizes"), Refusal("\"GET\\r\\nFLUSHALL\"", "recognizes"), Refusal("\"\"", "recognizes"),
        Refusal("\"GET\\x00\" a", "recognizes"), Refusal("\u{212A}EYS *", "recognizes"), Refusal("GET\u{A0}a", "recognizes"),
        Refusal("# GET a", "recognizes"), Refusal("GET \"a", "could not be read"), Refusal("GET a\nFLUSHALL", "every key"),
        Refusal("GET a\nGET b", "one statement"), Refusal("GET a\rFLUSHALL", "every key"), Refusal("", "no statement"),
    ])
    func refuses(_ refusal: Refusal) { expectRefused(refusal.text, .redis, because: refusal.reason) }

    @Test func warnsAboutKEYS() {
        expectAllowed("KEYS *", .redis, warns: true)
        #expect(assess("keys *", .redis).warnings.contains { $0.message.contains("blocks the server") })
    }

    /// Redis stores the count in a key whose count is out of date; with several keys it cannot.
    @Test func saysThatPFCOUNTCanChangeTheKey() {
        expectAllowed("PFCOUNT visitors", .redis)
        #expect(assess("pfcount visitors", .redis).warnings.map(\.severity) == [.info])
        #expect(assess("PFCOUNT a b", .redis).warnings == [])
    }

    /// `SORT_RO` does not exist before Redis 7.
    @Test func suggestsOnlyWhatTheServerHas() {
        expectRefused("SORT l", .redis, because: "Redis 7 or later")
        expectRefused("SORT l", .redis, because: "without sorting")
    }

    @Test func neverShowsArguments() {
        for text in ["AUTH user hunter2", "CONFIG SET requirepass hunter2", "CONFIG hunter2", "CLIENT hunter2", "HELLO 3 AUTH u hunter2", "SET k hunter2"] {
            #expect(!"\(assess(text, .redis))".lowercased().contains("hunter2"))
        }
    }
}

@Suite struct MemcachedCorpusTests {
    @Test(arguments: [
        "get a", "GET a b", "gets a", "version", "stats", "stats items", "stats slabs", "stats settings", "stats conns", "stats cachedump 1 10",
        "lru_crawler metadump all", "mn", "me a", "me YQ== b", "mg a", "mg a v t f s c k h l", "mg a v O123 C5 u", "mg a v P1 L",
        "stats extstore", "stats detail dump",
    ])
    func allows(_ text: String) { expectAllowed(text, .memcached) }

    @Test(arguments: [
        Refusal("gat 60 a", "expiration"), Refusal("gats 60 a", "expiration"), Refusal("touch a 60", "expiration"), Refusal("set a 0 0 \"x\"", "Writes"),
        Refusal("add a 0 0 \"x\"", "Writes"), Refusal("cas a 0 0 1 \"x\"", "Writes"), Refusal("append a 0 0 \"x\"", "Writes"), Refusal("delete a", "Deletes"),
        Refusal("incr a 1", "counter"), Refusal("decr a 1", "counter"), Refusal("flush_all", "every key"), Refusal("FLUSH_ALL 10", "every key"),
        Refusal("verbosity 2", "log level"), Refusal("stats reset", "stats"), Refusal("stats detail on", "stats"), Refusal("stats sizes_enable", "stats"),
        Refusal("stats ITEMS", "stats"), Refusal("mg a T30", "flags"), Refusal("mg a v t E5", "flags"), Refusal("mg a N30", "flags"), Refusal("mg a R30 v", "flags"),
        Refusal("stats threads", "stats"), Refusal("stats detail", "stats"), Refusal("stats detail dump x", "stats"), Refusal("stats items x", "stats"),
        Refusal("mg a z", "flags"), Refusal("mg a v1", "flags"), Refusal("me a x", "flags"), Refusal("ms a \"x\"", "Writes"), Refusal("md a", "Deletes"),
        Refusal("ma a", "counter"), Refusal("shutdown", "could not be read"), Refusal("lru_crawler enable", "could not be read"),
        Refusal("get a\nflush_all", "every key"), Refusal("get a\nget b", "one statement"), Refusal("get \"a\\r\\nflush_all\"", "could not be read"),
        Refusal("", "no statement"),
    ])
    func refuses(_ refusal: Refusal) { expectRefused(refusal.text, .memcached, because: refusal.reason) }
}
