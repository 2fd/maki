extension LanguageFeatures {
    static let sqlite: Self = [
        .scripts, .triggerBodies,
        .textScripts, .storedRoutines, .replaceStatement, .conflictClauses, .virtualTables,
        .stringsAreNames, .internalTables, .restoresInTransaction,
    ]
}

extension SQLVocabulary {
    /// The keywords are all the ones of `sqlite3_keyword_name`, which are few enough, and then the types and what PRAGMAs need.
    /// https://www.sqlite.org/lang_keywords.html
    static let sqlite = SQLVocabulary(keywords: """
        ABORT ACTION ADD AFTER ALL ALTER ALWAYS ANALYZE AND ANY AS ASC ATTACH AUTOINCREMENT BEFORE BEGIN BETWEEN BLOB BY CASCADE CASE CAST CHECK
        COLLATE COLUMN COMMIT CONFLICT CONSTRAINT CREATE CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE DEFAULT DEFERRABLE
        DEFERRED DELETE DESC DETACH DISTINCT DO DROP EACH ELSE END ESCAPE EXCEPT EXCLUDE EXCLUSIVE EXISTS EXPLAIN FAIL FALSE FILTER FIRST FOLLOWING FOR
        FOREIGN FROM FULL GENERATED GLOB GROUP GROUPS HAVING IF IGNORE IMMEDIATE IN INDEX INDEXED INITIALLY INNER INSERT INSTEAD INTEGER INTERSECT
        INTO IS ISNULL JOIN KEY LAST LEFT LIKE LIMIT MATCH MATERIALIZED NATURAL NO NOCASE NOT NOTHING NOTNULL NULL NULLS NUMERIC OF OFFSET ON OR ORDER
        OTHERS OUTER OVER PARTITION PLAN PRAGMA PRECEDING PRIMARY QUERY RAISE RANGE REAL RECURSIVE REFERENCES REGEXP REINDEX RELEASE RENAME REPLACE
        RESTRICT RETURNING RIGHT ROLLBACK ROW ROWID ROWS SAVEPOINT SELECT SET STORED STRICT TABLE TEMP TEMPORARY TEXT THEN TIES TO TRANSACTION TRIGGER
        TRUE UNBOUNDED UNION UNIQUE UPDATE USING VACUUM VALUES VIEW VIRTUAL WHEN WHERE WINDOW WITH WITHOUT
        """, functions: """
        abs acos asin atan atan2 avg bm25 ceil changes char coalesce concat concat_ws cos count cume_dist date datetime degrees dense_rank exp
        first_value floor format group_concat hex highlight ifnull iif instr json json_array json_array_length json_each json_error_position
        json_extract json_group_array json_group_object json_insert json_object json_patch json_pretty json_quote json_remove json_replace json_set
        json_tree json_type json_valid jsonb jsonb_extract julianday lag last_insert_rowid last_value lead length like likely ln log log10 log2 lower
        ltrim max min mod nth_value ntile nullif octet_length percent_rank pi pow power pragma_foreign_key_list pragma_index_info pragma_index_list
        pragma_table_info pragma_table_list pragma_table_xinfo printf quote radians random randomblob rank replace round row_number rtrim sign sin
        snippet soundex sqlite_version sqrt strftime string_agg substr substring sum tan time timediff total total_changes trim trunc typeof unhex
        unicode unixepoch unlikely upper zeroblob
        """)
}
