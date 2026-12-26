extension PolicyFeatures {
    static let sqlite: Self = [.valuesStatement, .pragmas]
}

/// PRAGMAs, which are the settings of SQLite and its catalog. Many change something without a value, such as `optimize`, and some do it while
/// SQLite only prepares the statement, so what is in no list here is refused.
/// https://www.sqlite.org/pragma.html
enum SQLitePragmas {
    /// Without a value they only answer. With one they change a setting.
    static let settings = words("""
        application_id auto_vacuum automatic_index busy_timeout cache_size cache_spill cell_size_check checkpoint_fullfsync collation_list compile_options
        data_version defer_foreign_keys encoding foreign_keys freelist_count fullfsync function_list ignore_check_constraints journal_size_limit
        legacy_alter_table locking_mode max_page_count module_list page_count page_size pragma_list query_only recursive_triggers
        reverse_unordered_selects schema_version secure_delete synchronous temp_store threads trusted_schema user_version
        """)
    /// Between brackets they take the name of what they show, or a limit.
    static let questions = words("""
        foreign_key_check foreign_key_list index_info index_list index_xinfo integrity_check quick_check table_info table_list table_xinfo
        """)
    /// Not a danger for the data, but nobody asked for it: the folder of the file has the name of the user.
    static let place = "database_list"

    static func isRead(_ name: String) -> Bool { settings.contains(name) || questions.contains(name) }
}

extension StatementHeads {
    /// `nil` for the statements that SQLite has in common with the others.
    static func sqlite(_ head: String) -> StatementHeads? {
        switch head {
        case "ATTACH": .init(message: "ATTACH opens another database file, or creates it.", kind: .administration)
        case "DETACH": .init(message: "DETACH closes a database file.", kind: .administration)
        case "VACUUM": .init(message: "VACUUM rewrites the database, or writes a copy of it to a file.", kind: .administration)
        case "REINDEX": .init(message: "REINDEX builds indexes again.", kind: .write, action: .update)
        case "ANALYZE": .init(message: "ANALYZE writes statistics about the indexes.", kind: .write, action: .update)
        default: nil
        }
    }
}

extension FunctionCatalog {
    /// SQLite and its own extensions, the ones of its command line, libSQL, sqlean, SpatiaLite, and others in known attacks.
    static let sqlite = FunctionCatalog([
        (.nativeCode, "load_extension fts3_tokenizer"),
        (.localFiles, """
            readfile writefile edit fsdir lsdir lsmode mkdir symlink zipfile blobtofile blobfromfile importshp exportshp importdbf exportdbf importdxf
            exportdxf importgeojson exportgeojson importwfs importxls exportkml xb_loadxml xb_storexml
            """),
        (.hiddenCode, "eval define undefine define_free bytecode tables_used explain sha1_query sha3_query statement_vtab"),
        (.searchIndex, "optimize"),
        (.logs, "sqlite_log"),
        (.catalog, "initspatialmetadata initspatialmetadatafull addgeometrycolumn recovergeometrycolumn discardgeometrycolumn createspatialindex disablespatialindex"),
    ], prefixes: [
        (.localFiles, "fileio_"),
        (.network, "http_ curl_"),
        (.catalog, "sqlite_rename_ sqlite_drop_ sqlite_add_"),
    ], schemas: [], exceptions: "", safe: SafeFunctions.sqlite, systemSchema: "main", syntaxWords: """
        CAST ESCAPE FILTER GLOB INDEXED KEY MATCH OVER PARTITION RAISE REGEXP
        """, tables: [
        (.rawPages, "sqlite_dbpage sqlite_dbdata sqlite_dbptr sqlite_btreeinfo"),
        (.localFiles, "fsdir lsdir zipfile fileio_ls fileio_scan"),
        (.hiddenCode, "bytecode tables_used explain"),
        (.otherStatements, "sqlite_stmt"),
    ])
}

extension SafeFunctions {
    /// Also the ones of libSQL, and the common extensions that only compute.
    static let sqlite = words("""
        abs acos acosh asin asinh atan atan2 atanh avg cast ceil ceiling changes char coalesce concat concat_ws cos cosh count cume_dist current_date
        current_time current_timestamp date datetime degrees dense_rank exp first_value floor format glob group_concat hex if ifnull iif instr
        julianday lag last_insert_rowid last_value lead length like likelihood likely ln log log10 log2 lower ltrim match max median min mod nth_value
        ntile nullif octet_length percent_rank percentile percentile_cont percentile_disc pi pow power printf quote radians random randomblob rank
        regexp replace round row_number rtrim sign sin sinh soundex sqlite_compileoption_get sqlite_compileoption_used sqlite_offset sqlite_source_id
        sqlite_version sqrt stddev strftime string_agg substr substring subtype sum tan tanh time timediff total total_changes trim trunc typeof unhex
        unicode unistr unistr_quote unixepoch unlikely upper uuid uuid_blob uuid_str zeroblob generate_series stats variance

        json json_array json_array_insert json_array_length json_each json_error_position json_extract json_group_array json_group_object json_insert
        json_object json_patch json_pretty json_quote json_remove json_replace json_set json_tree json_type json_valid jsonb jsonb_array
        jsonb_array_insert jsonb_each jsonb_extract jsonb_group_array jsonb_group_object jsonb_insert jsonb_object jsonb_patch jsonb_remove
        jsonb_replace jsonb_set jsonb_tree

        bm25 highlight matchinfo offsets snippet fts5_get_locale fts5_insttoken fts5_locale fts5_source_id
        rtreecheck rtreedepth rtreenode dbstat carray decimal decimal_add decimal_cmp decimal_mul decimal_sub decimal_sum ieee754 ieee754_exponent
        ieee754_from_blob ieee754_from_int ieee754_inc ieee754_mantissa ieee754_to_blob ieee754_to_int
        geopoly_area geopoly_bbox geopoly_blob geopoly_contains_point geopoly_json geopoly_overlap geopoly_regular geopoly_svg geopoly_within

        vector vector1bit vector8 vector16 vector32 vector64 vectorb16 vector_extract vector_distance_cos vector_distance_l2 vector_top_k uuid4 uuid7

        varchar character nchar nvarchar decimal numeric float double real tinyint smallint mediumint int integer bigint text blob boolean
        """).union((SQLitePragmas.settings.union(SQLitePragmas.questions)).map { "pragma_\($0)" })
}
