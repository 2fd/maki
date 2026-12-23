extension LanguageFeatures {
    static let mysql: Self = [
        .scripts, .backslashEscapes, .mysqlCommands,
        .storedRoutines, .sequencesInSomeServers, .analyzeStatement, .replaceStatement, .definitionOptions, .alterWaits, .alterChecks,
        .databasesInNames,
        .mergeTables, .partitionActions, .tablesForViews,
    ]
}

extension SQLVocabulary {
    static let mysql = SQLVocabulary(keywords: (commonKeywords + Vocabulary.words("""
        ACCESSIBLE AFTER AGAINST ALGORITHM AUTO_INCREMENT BEFORE BLOB CHANGE CHARSET CONVERT DATABASES DATETIME DAY DAY_HOUR DAY_MINUTE
        DAY_SECOND DEALLOCATE DEFINER DELAYED DELIMITER DESCRIBE DISTINCTROW DIV DUAL DUPLICATE EACH ELSEIF ENGINE ENGINES ENUM EVENT
        EXIT FIELDS FLUSH FORCE FULLTEXT GENERATED GLOBAL HANDLER HIGH_PRIORITY HOUR IGNORE INFILE INVOKER ITERATE KEYS KILL LEAVE LINES
        LOAD LOCAL LOCALTIME LOCALTIMESTAMP LONGBLOB LONGTEXT LOOP LOW_PRIORITY MASTER MATCH MEDIUMBLOB MEDIUMINT MEDIUMTEXT MEMBER MINUTE
        MOD MODIFY MONTH OPTIMIZE OPTION OPTIONALLY OUTFILE DUMPFILE PROCESSLIST PURGE QUARTER READ REGEXP REPEAT REQUIRE RESIGNAL
        RLIKE SECOND SEPARATOR SIGNAL SPATIAL SQL_CALC_FOUND_ROWS STATUS STORED STRAIGHT_JOIN TABLES TINYBLOB TINYINT TINYTEXT UNDO UNLOCK
        UNSIGNED UNTIL USAGE USE UTC_DATE UTC_TIME UTC_TIMESTAMP VARBINARY VARIABLES VIRTUAL WARNINGS WEEK WHILE WRITE XOR YEAR ZEROFILL
        """)).sorted(), functions: commonFunctions + Vocabulary.words("""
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
        """))
}
