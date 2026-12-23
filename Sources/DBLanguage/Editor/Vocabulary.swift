import DBCore

/// Words offered by the editor for completion and used to color text.
public enum Vocabulary {
    /// SQL keywords in uppercase, Redis and memcached commands, or mongosh words.
    public static func keywords(for language: QueryLanguage) -> [String] {
        switch language {
        case .sql(.postgres): postgresKeywords
        case .sql(.mysql): mysqlKeywords
        case .redis: redisCommands
        case .memcached: memcachedCommands
        case .mongo: ["db", "show", "collections", "dbs", "new", "true", "false", "null"]
        }
    }

    /// Common functions; for MongoDB, collection methods, constructors and operators.
    public static func functions(for language: QueryLanguage) -> [String] {
        switch language {
        case .sql(.postgres): commonFunctions + postgresFunctions
        case .sql(.mysql): commonFunctions + mysqlFunctions
        case .redis, .memcached: []
        case .mongo: mongoMethods + MongoConstructor.allCases.map(\.rawValue) + mongoOperators
        }
    }

    static func keywordSet(for language: QueryLanguage) -> Set<String> {
        switch language {
        case .sql(.postgres): postgresKeywordSet
        case .sql(.mysql): mysqlKeywordSet
        case .redis: redisCommandSet
        case .memcached: memcachedCommandSet
        case .mongo: ["show", "new", "true", "false", "null"]
        }
    }

    private static let postgresKeywordSet = Set(postgresKeywords)
    private static let mysqlKeywordSet = Set(mysqlKeywords)
    private static let redisCommandSet = Set(redisCommands)
    private static let memcachedCommandSet = Set(memcachedCommands)

    private static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    // MARK: SQL

    private static let commonKeywords = words("""
        ADD ALL ALTER ANALYZE AND ANY AS ASC BEGIN BETWEEN BIGINT BINARY BOOLEAN BY CALL CASCADE CASE CAST CHAR CHARACTER CHECK COLLATE
        COLUMN COLUMNS COMMENT COMMIT CONSTRAINT CREATE CROSS CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DATABASE DATE
        DECIMAL DECLARE DEFAULT DELETE DESC DISTINCT DO DOUBLE DROP ELSE END ESCAPE EXCEPT EXECUTE EXISTS EXPLAIN FALSE FETCH FILTER
        FIRST FLOAT FOLLOWING FOR FOREIGN FROM FULL FUNCTION GRANT GROUP GROUPING HAVING IF IN INDEX INNER INSERT INT INTEGER INTERSECT
        INTERVAL INTO IS JOIN JSON KEY LAST LATERAL LEFT LIKE LIMIT LOCK NATURAL NEXT NOT NULL NULLS NUMERIC OF OFFSET ON OR ORDER OUTER
        OVER PARTITION PRECEDING PRECISION PREPARE PRIMARY PROCEDURE RANGE RECURSIVE REFERENCES RELEASE RENAME REPLACE RESTRICT
        RETURN RETURNS REVOKE RIGHT ROLE ROLLBACK ROW ROWS SAVEPOINT SCHEMA SELECT SESSION SET SHARE SHOW SMALLINT SOME START TABLE
        TEMPORARY TEXT THEN TIME TIMESTAMP TO TRANSACTION TRIGGER TRUE TRUNCATE UNBOUNDED UNION UNIQUE UPDATE USER USING VALUES VARCHAR
        VIEW WHEN WHERE WINDOW WITH WITHOUT WORK
        """)

    private static let postgresKeywords = (commonKeywords + words("""
        ANALYSE ARRAY ASYMMETRIC AUTHORIZATION BIGSERIAL BIT BYTEA CLUSTER CONCURRENTLY CONFLICT CONTINUE COPY CURRENT CURSOR DEALLOCATE
        DEFERRABLE DEFERRED DISABLE DISCARD DOMAIN ENABLE ENUM EXCLUDE EXTENSION EXTRACT FREEZE GENERATED GROUPS IDENTITY ILIKE IMMUTABLE
        INCLUDE INET INHERITS INITIALLY INSTEAD ISNULL JSONB LANGUAGE LISTEN LOCALTIME LOCALTIMESTAMP LOCKED LOGGED MATERIALIZED MERGE
        MATCHED NOTHING NOTIFY NOTNULL NOWAIT ONLY ORDINALITY OVERLAPS OWNER PLACING POLICY PUBLICATION REAL REFRESH REINDEX RESET
        RETURNING RULE SECURITY SEQUENCE SERIAL SESSION_USER SETOF SIMILAR SKIP STABLE STATISTICS STORED STRICT SUBSCRIPTION SYMMETRIC
        TABLESAMPLE TABLESPACE TEMP TIES TIMESTAMPTZ TIMETZ TYPE UNLISTEN UNLOGGED UUID VACUUM VARIADIC VERBOSE VOLATILE WITHIN ZONE
        """)).sorted()

    private static let mysqlKeywords = (commonKeywords + words("""
        ACCESSIBLE AFTER AGAINST ALGORITHM AUTO_INCREMENT BEFORE BLOB CHANGE CHARSET CONVERT DATABASES DATETIME DAY DAY_HOUR DAY_MINUTE
        DAY_SECOND DEALLOCATE DEFINER DELAYED DELIMITER DESCRIBE DISTINCTROW DIV DUAL DUPLICATE EACH ELSEIF ENGINE ENGINES ENUM EVENT
        EXIT FIELDS FLUSH FORCE FULLTEXT GENERATED GLOBAL HANDLER HIGH_PRIORITY HOUR IGNORE INFILE INVOKER ITERATE KEYS KILL LEAVE LINES
        LOAD LOCAL LOCALTIME LOCALTIMESTAMP LONGBLOB LONGTEXT LOOP LOW_PRIORITY MASTER MATCH MEDIUMBLOB MEDIUMINT MEDIUMTEXT MEMBER MINUTE
        MOD MODIFY MONTH OPTIMIZE OPTION OPTIONALLY OUTFILE DUMPFILE PROCESSLIST PURGE QUARTER READ REGEXP REPEAT REQUIRE RESIGNAL
        RLIKE SECOND SEPARATOR SIGNAL SPATIAL SQL_CALC_FOUND_ROWS STATUS STORED STRAIGHT_JOIN TABLES TINYBLOB TINYINT TINYTEXT UNDO UNLOCK
        UNSIGNED UNTIL USAGE USE UTC_DATE UTC_TIME UTC_TIMESTAMP VARBINARY VARIABLES VIRTUAL WARNINGS WEEK WHILE WRITE XOR YEAR ZEROFILL
        """)).sorted()

    private static let commonFunctions = words("""
        abs avg ceil char_length coalesce concat concat_ws count cume_dist dense_rank exp first_value floor greatest lag last_value lead
        least length ln log lower lpad ltrim max min mod nth_value ntile now nullif percent_rank pi position power radians rank
        regexp_replace repeat replace reverse round row_number rpad rtrim sign sqrt substring sum trim upper version
        """)

    private static let postgresFunctions = words("""
        age array_agg array_append array_length array_position array_remove array_to_string bool_and bool_or cardinality clock_timestamp
        current_database current_schema current_setting date_bin date_part date_trunc decode encode every format gen_random_uuid
        generate_series initcap isfinite json_agg json_build_array json_build_object json_object_agg jsonb_agg jsonb_array_elements
        jsonb_array_elements_text jsonb_array_length jsonb_build_array jsonb_build_object jsonb_each jsonb_each_text jsonb_extract_path
        jsonb_extract_path_text jsonb_object_agg jsonb_object_keys jsonb_path_exists jsonb_path_query jsonb_pretty jsonb_set jsonb_strip_nulls
        jsonb_typeof justify_interval left make_date make_interval make_timestamptz md5 mode num_nonnulls num_nulls octet_length overlay
        percentile_cont percentile_disc pg_column_size pg_database_size pg_get_indexdef pg_get_viewdef pg_relation_size pg_size_pretty
        pg_table_size pg_total_relation_size pg_typeof plainto_tsquery quote_ident quote_literal random regexp_match regexp_matches
        regexp_split_to_table right row_to_json setseed sha256 split_part starts_with statement_timestamp stddev string_agg
        string_to_array string_to_table strpos substr to_char to_date to_json to_jsonb to_number to_timestamp to_tsquery to_tsvector
        translate trunc ts_headline ts_rank unnest variance websearch_to_tsquery width_bucket
        """)

    private static let mysqlFunctions = words("""
        adddate addtime aes_decrypt aes_encrypt any_value ascii bin bin_to_uuid bit_and bit_count bit_or bit_xor ceiling char connection_id
        conv convert_tz crc32 curdate current_role curtime database date_add date_format date_sub datediff dayname dayofmonth dayofweek
        dayofyear elt export_set field find_in_set format found_rows from_base64 from_days from_unixtime group_concat hex if ifnull
        inet_aton inet_ntoa insert instr json_array json_arrayagg json_contains json_contains_path json_depth json_extract json_keys
        json_length json_merge_patch json_object json_objectagg json_overlaps json_pretty json_quote json_remove json_search json_set
        json_table json_type json_unquote json_valid json_value last_day last_insert_id lcase left locate log10 log2 makedate maketime md5
        microsecond mid monthname oct octet_length ord period_add period_diff pow quote rand regexp_instr regexp_like regexp_substr right
        row_count sec_to_time sha1 sha2 soundex space std stddev stddev_pop stddev_samp str_to_date strcmp subdate substr
        substring_index subtime sysdate time_format time_to_sec timediff timestampadd timestampdiff to_base64 to_days truncate ucase
        unhex unix_timestamp uuid uuid_to_bin var_pop var_samp variance weekday weekofyear yearweek
        """)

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
