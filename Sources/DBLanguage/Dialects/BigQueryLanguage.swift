extension LanguageFeatures {
    static let bigquery: Self = [.backslashEscapes, .scriptBlocks, .pathsInNames, .pipes]
}

extension SQLVocabulary {
    /// The reserved words, the ones of statements, clauses and scripts, and the types.
    /// https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/lexical#reserved_keywords
    static let bigquery = SQLVocabulary(keywords: """
        AGGREGATE ALL ALTER AND ANY ARRAY AS ASC ASSERT ASSERT_ROWS_MODIFIED AT BEGIN BETWEEN BIGNUMERIC BOOL BREAK BY BYTES CALL CASE CAST CLONE CLUSTER
        COLLATE COLUMN COLUMNS COMMIT CONTAINS CONTINUE COPY CREATE CROSS CUBE CURRENT DATE DATETIME DECLARE DEFAULT DEFINE DELETE DESC DISTINCT DO DROP
        ELSE ELSEIF END ENUM ESCAPE EXCEPT EXCEPTION EXCLUDE EXECUTE EXISTS EXPORT EXTEND EXTERNAL EXTRACT FALSE FETCH FLOAT64 FOLLOWING FOR FROM FULL
        FUNCTION GEOGRAPHY GRANT GROUP GROUPING GROUPS HASH HAVING IF IGNORE IMMEDIATE IN INFORMATION_SCHEMA INNER INSERT INT64 INTERSECT INTERVAL INTO IS
        ITERATE JOIN JSON KEY LATERAL LEAVE LEFT LIKE LIMIT LOAD LOOKUP LOOP MATERIALIZED MATCHED MERGE MODEL NATURAL NEW NO NOT NULL NULLS NUMERIC OF
        OFFSET ON OPTIONS OR ORDER OUTER OVER PARTITION PERCENT PIVOT PRECEDING PRIMARY PROCEDURE PROTO QUALIFY RAISE RANGE RECURSIVE RENAME REPEAT REPLACE
        RESPECT RETURN RETURNS REVOKE RIGHT ROLLBACK ROLLUP ROW ROWS SCHEMA SELECT SET SETS SNAPSHOT SOME STRING STRUCT SYSTEM SYSTEM_TIME TABLE
        TABLESAMPLE TEMP TEMPORARY THEN TIME TIMESTAMP TO TRANSACTION TREAT TRUE TRUNCATE UNBOUNDED UNION UNIQUE UNNEST UNPIVOT UNTIL UPDATE USING VALUE
        VALUES VIEW WHEN WHERE WHILE WINDOW WITH WITHIN WITHOUT ZONE
        """, functions: """
        abs any_value approx_count_distinct approx_quantiles approx_top_count approx_top_sum array_agg array_concat array_concat_agg array_first
        array_last array_length array_reverse array_slice array_to_string ascii avg bit_and bit_count bit_or bit_xor byte_length ceil char_length chr
        coalesce code_points_to_string concat contains_substr corr count countif covar_pop covar_samp cume_dist current_date current_datetime
        current_time current_timestamp date_add date_bucket date_diff date_sub date_trunc datetime_add datetime_diff datetime_sub datetime_trunc
        dense_rank div edit_distance ends_with error exp farm_fingerprint first_value floor format format_date format_datetime format_time
        format_timestamp from_base64 from_hex generate_array generate_date_array generate_timestamp_array generate_uuid greatest grouping
        ieee_divide ifnull initcap instr json_array json_extract json_extract_array json_extract_scalar json_keys
        json_object json_query json_query_array json_set json_strip_nulls json_type json_value json_value_array lag last_day last_value lead least
        left length ln log log10 logical_and logical_or lower lpad ltrim max max_by md5 min min_by mod
        normalize normalize_and_casefold nth_value ntile nullif parse_bignumeric parse_date parse_datetime parse_json
        parse_numeric parse_time parse_timestamp percent_rank percentile_cont percentile_disc pow power rand range_bucket rank regexp_contains
        regexp_extract regexp_extract_all regexp_instr regexp_replace repeat replace reverse right round row_number rpad rtrim safe_add safe_cast
        safe_convert_bytes_to_string safe_divide safe_multiply safe_negate safe_subtract search session_user sha1 sha256 sha512 sign soundex split
        sqrt st_area st_astext st_contains st_distance st_dwithin st_geogfromtext st_geogpoint st_intersects st_within starts_with stddev stddev_pop
        stddev_samp string_agg strpos substr substring sum time_add time_diff time_sub time_trunc timestamp_add timestamp_diff timestamp_micros
        timestamp_millis timestamp_seconds timestamp_sub timestamp_trunc to_base64 to_hex to_json to_json_string translate trim trunc unicode
        unix_date unix_micros unix_millis unix_seconds upper var_pop var_samp variance vector_search
        """)
}
