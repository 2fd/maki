import DBCore

/// Words offered by the editor for completion and used to color text.
public enum Vocabulary {
    /// SQL keywords in uppercase, Redis and memcached commands, or mongosh words.
    public static func keywords(for language: QueryLanguage) -> [String] {
        switch language {
        case .sql(let dialect): dialect.vocabulary.keywords
        case .redis: redisCommands
        case .memcached: memcachedCommands
        case .mongo: ["db", "show", "collections", "dbs", "new", "true", "false", "null"]
        }
    }

    /// Common functions; for MongoDB, collection methods, constructors and operators.
    public static func functions(for language: QueryLanguage) -> [String] {
        switch language {
        case .sql(let dialect): dialect.vocabulary.functions
        case .redis, .memcached: []
        case .mongo: mongoMethods + MongoConstructor.allCases.map(\.rawValue) + mongoOperators
        }
    }

    static func keywordSet(for language: QueryLanguage) -> Set<String> {
        switch language {
        case .sql(let dialect): dialect.vocabulary.keywordSet
        case .redis: redisCommandSet
        case .memcached: memcachedCommandSet
        case .mongo: ["show", "new", "true", "false", "null"]
        }
    }

    private static let redisCommandSet = Set(redisCommands)
    private static let memcachedCommandSet = Set(memcachedCommands)

    static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    // MARK: Key-value

    private static let redisCommands = words("""
        ACL APPEND AUTH BGREWRITEAOF BGSAVE BITCOUNT BITFIELD BITFIELD_RO BITOP BITPOS BLMOVE BLMPOP BLPOP BRPOP BRPOPLPUSH BZMPOP BZPOPMAX
        BZPOPMIN CLIENT CLUSTER COMMAND CONFIG COPY DBSIZE DEBUG DECR DECRBY DEL DISCARD DUMP ECHO EVAL EVALSHA EVALSHA_RO EVAL_RO EXEC EXISTS
        EXPIRE EXPIREAT EXPIRETIME FAILOVER FCALL FCALL_RO FLUSHALL FLUSHDB FUNCTION GEOADD GEODIST GEOHASH GEOPOS GEORADIUS GEORADIUS_RO
        GEORADIUSBYMEMBER GEORADIUSBYMEMBER_RO GEOSEARCH GEOSEARCHSTORE GET GETBIT GETDEL GETEX GETRANGE GETSET HDEL HELLO HEXISTS HEXPIRE
        HEXPIRETIME HGET HGETALL HGETDEL HGETEX HINCRBY HINCRBYFLOAT HKEYS HLEN HMGET HMSET HPERSIST HPEXPIRE HPTTL HRANDFIELD HSCAN HSET HSETEX HSETNX
        HSTRLEN HTTL HVALS INCR INCRBY INCRBYFLOAT INFO KEYS LASTSAVE LATENCY LCS LINDEX LINSERT LLEN LMOVE LMPOP LOLWUT LPOP LPOS LPUSH LPUSHX
        LRANGE LREM LSET LTRIM MEMORY MGET MIGRATE MODULE MONITOR MOVE MSET MSETNX MULTI OBJECT PERSIST PEXPIRE PEXPIREAT PEXPIRETIME PFADD PFCOUNT
        PFMERGE PING PSETEX PSUBSCRIBE PSYNC PTTL PUBLISH PUBSUB PUNSUBSCRIBE QUIT RANDOMKEY READONLY READWRITE RENAME RENAMENX REPLICAOF
        RESET RESTORE ROLE RPOP RPOPLPUSH RPUSH RPUSHX SADD SAVE SCAN SCARD SCRIPT SDIFF SDIFFSTORE SELECT SET SETBIT SETEX SETNX SETRANGE SHUTDOWN
        SINTER SINTERCARD SINTERSTORE SISMEMBER SLAVEOF SLOWLOG SMEMBERS SMISMEMBER SMOVE SORT SORT_RO SPOP SPUBLISH SRANDMEMBER SREM SSCAN
        SSUBSCRIBE STRLEN SUBSCRIBE SUBSTR SUNION SUNIONSTORE SUNSUBSCRIBE SWAPDB SYNC TIME TOUCH TTL TYPE UNLINK UNSUBSCRIBE UNWATCH WAIT WAITAOF
        WATCH XACK XADD XAUTOCLAIM XCLAIM XDEL XGROUP XINFO XLEN XPENDING XRANGE XREAD XREADGROUP XREVRANGE XSETID XTRIM ZADD ZCARD ZCOUNT ZDIFF
        ZDIFFSTORE ZINCRBY ZINTER ZINTERCARD ZINTERSTORE ZLEXCOUNT ZMPOP ZMSCORE ZPOPMAX ZPOPMIN ZRANDMEMBER ZRANGE ZRANGEBYLEX ZRANGEBYSCORE
        ZRANGESTORE ZRANK ZREM ZREMRANGEBYLEX ZREMRANGEBYRANK ZREMRANGEBYSCORE ZREVRANGE ZREVRANGEBYLEX ZREVRANGEBYSCORE ZREVRANK ZSCAN ZSCORE
        ZUNION ZUNIONSTORE
        """)

    private static let memcachedCommands = words("""
        add append cas decr delete flush_all gat gats get gets incr lru_crawler ma md me mg mn ms prepend replace set stats touch verbosity version
        """)

    // MARK: MongoDB

    private static let mongoMethods = words("""
        aggregate count countDocuments deleteMany deleteOne distinct estimatedDocumentCount explain find findOne getCollection getIndexes hint
        insertMany insertOne limit pretty projection replaceOne runCommand skip sort toArray updateMany updateOne
        """)

    private static let mongoOperators = words("""
        $abs $add $addFields $addToSet $all $and $arrayElemAt $arrayToObject $avg $bucket $ceil $concat $cond $convert $count $currentDate
        $dateAdd $dateDiff $dateToString $dateTrunc $divide $each $elemMatch $eq $exists $expr $facet $filter $first $floor $geoNear $getField $graphLookup $group
        $gt $gte $ifNull $in $inc $indexOfArray $isArray $last $let $limit $literal $lookup $lt $lte $map $match $max $mergeObjects $min $mod
        $mul $multiply $ne $nin $nor $not $objectToArray $or $pop $pow $project $pull $push $range $reduce $regex $regexMatch $rename
        $replaceRoot $replaceWith $round $sample $search $set $setOnInsert $setUnion $setWindowFields $size $skip $slice $sort $sortByCount $split
        $substrCP $subtract $sum $switch $text $toDate $toInt $toLower $toObjectId $toString $toUpper $trim $type $unionWith $unset $unwind $where $zip
        """)
}
