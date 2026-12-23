extension LanguageFeatures {
    static let postgres: Self = [
        .scripts, .foldedNames, .unicodeNames, .psqlCommands,
        .copy, .textScripts, .severalStatements, .bodiesInStrings,
        .searchPath, .schemas, .indexesInSchemas,
        .cascade, .inheritance, .callsInDumps, .restoresInTransaction,
    ]
}

extension SQLVocabulary {
    static let postgres = SQLVocabulary(keywords: (commonKeywords + Vocabulary.words("""
        ANALYSE ARRAY ASYMMETRIC AUTHORIZATION BIGSERIAL BIT BYTEA CLUSTER CONCURRENTLY CONFLICT CONTINUE COPY CURRENT CURSOR DEALLOCATE
        DEFERRABLE DEFERRED DISABLE DISCARD DOMAIN ENABLE ENUM EXCLUDE EXTENSION EXTRACT FREEZE GENERATED GROUPS IDENTITY ILIKE IMMUTABLE
        INCLUDE INET INHERITS INITIALLY INSTEAD ISNULL JSONB LANGUAGE LISTEN LOCALTIME LOCALTIMESTAMP LOCKED LOGGED MATERIALIZED MERGE
        MATCHED NOTHING NOTIFY NOTNULL NOWAIT ONLY ORDINALITY OVERLAPS OWNER PLACING POLICY PUBLICATION REAL REFRESH REINDEX RESET
        RETURNING RULE SECURITY SEQUENCE SERIAL SESSION_USER SETOF SIMILAR SKIP STABLE STATISTICS STORED STRICT SUBSCRIPTION SYMMETRIC
        TABLESAMPLE TABLESPACE TEMP TIES TIMESTAMPTZ TIMETZ TYPE UNLISTEN UNLOGGED UUID VACUUM VARIADIC VERBOSE VOLATILE WITHIN ZONE
        """)).sorted(), functions: commonFunctions + Vocabulary.words("""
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
        """))
}
