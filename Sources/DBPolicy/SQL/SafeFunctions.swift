/// Built-in functions, and those of common extensions, that only compute or read. A name outside of these lists is still allowed
/// in read-only, with a warning that names it.
enum SafeFunctions {
    static let postgres = common.union(words("""
        abs acos acosd acosh asin asind asinh atan atan2 atan2d atand atanh cbrt ceil ceiling cos cosd cosh cot cotd degrees div erf erfc exp factorial
        floor gamma gcd lcm lgamma ln log log10 min_scale mod pi power radians random random_normal round scale setseed sign sin sind sinh sqrt tan
        tand tanh trim_scale trunc width_bucket

        ascii bit_length btrim casefold char_length character_length chr concat concat_ws convert convert_from convert_to decode encode format
        initcap left length lower lpad ltrim md5 normalize octet_length overlay parse_ident pg_client_encoding position quote_ident quote_literal
        quote_nullable regexp_count regexp_instr regexp_like regexp_match regexp_matches regexp_replace regexp_split_to_array
        regexp_split_to_table regexp_substr repeat replace reverse right rpad rtrim split_part starts_with string_to_array string_to_table strpos
        substr substring to_ascii to_bin to_hex to_oct translate trim unicode_assigned unicode_version icu_unicode_version unistr upper
        bit_count get_bit get_byte set_bit set_byte sha224 sha256 sha384 sha512 crc32 crc32c
        like notlike textlike similar_escape collation

        to_char to_date to_number to_timestamp age clock_timestamp date_add date_bin date_part date_subtract date_trunc extract isfinite
        justify_days justify_hours justify_interval make_date make_interval make_time make_timestamp make_timestamptz now statement_timestamp timeofday
        transaction_timestamp timezone overlaps current_date current_time current_timestamp localtime localtimestamp current_user session_user user

        bool boolean int2 int4 int8 int integer smallint bigint float4 float8 real precision varying text name bytea date json jsonb
        uuid xml inet cidr macaddr macaddr8 oid regclass regproc regtype varchar char bpchar character nchar numeric decimal dec float bit varbit time timetz
        timestamp timestamptz interval point line lseg box path polygon circle money

        enum_first enum_last enum_range area center diagonal diameter height isclosed isopen npoints pclose popen radius slope width bound_box
        abbrev broadcast family host hostmask inet_merge inet_same_family masklen netmask network set_masklen macaddr8_set7bit

        array_to_tsvector get_current_ts_config numnode plainto_tsquery phraseto_tsquery websearch_to_tsquery querytree setweight strip to_tsquery
        to_tsvector json_to_tsvector jsonb_to_tsvector ts_delete ts_filter ts_headline ts_rank ts_rank_cd tsquery_phrase tsvector_to_array ts_debug
        ts_lexize ts_parse ts_token_type gen_random_uuid uuidv4 uuidv7 uuid_extract_timestamp uuid_extract_version
        xmlagg xmlattributes xmlcomment xmlconcat xmlelement xmlexists xmlforest xmlparse xmlpi xmlroot xmlserialize xmltable xmltext xmlnamespaces
        xml_is_well_formed xml_is_well_formed_document xml_is_well_formed_content xpath xpath_exists

        array_to_json row_to_json to_json to_jsonb json_array json_arrayagg json_build_array json_build_object json_object json_objectagg json_scalar
        json_serialize json_exists json_query json_value json_table jsonb_build_array jsonb_build_object jsonb_object json_array_elements
        jsonb_array_elements json_array_elements_text jsonb_array_elements_text json_array_length jsonb_array_length json_each jsonb_each json_each_text
        jsonb_each_text json_extract_path jsonb_extract_path json_extract_path_text jsonb_extract_path_text json_object_keys jsonb_object_keys
        json_populate_record jsonb_populate_record jsonb_populate_record_valid json_populate_recordset jsonb_populate_recordset json_to_record
        jsonb_to_record json_to_recordset jsonb_to_recordset jsonb_concat jsonb_contains jsonb_exists jsonb_set jsonb_set_lax jsonb_insert json_strip_nulls
        jsonb_strip_nulls jsonb_path_exists jsonb_path_match jsonb_path_query jsonb_path_query_array jsonb_path_query_first jsonb_path_exists_tz
        jsonb_path_match_tz jsonb_path_query_tz jsonb_path_query_array_tz jsonb_path_query_first_tz jsonb_pretty json_typeof jsonb_typeof columns

        coalesce nullif greatest least num_nonnulls num_nulls array_append array_cat array_dims array_fill array_length array_lower array_ndims
        array_position array_positions array_prepend array_remove array_replace array_reverse array_sample array_shuffle array_sort array_to_string
        array_upper cardinality trim_array unnest range_agg range_intersect_agg range_merge multirange isempty lower_inc lower_inf upper_inc upper_inf
        int4range int8range numrange tsrange tstzrange daterange int4multirange int8multirange nummultirange tsmultirange tstzmultirange datemultirange
        any_value array_agg avg bit_and bit_or bit_xor bool_and bool_or count every json_agg json_agg_strict jsonb_agg jsonb_agg_strict json_object_agg
        json_object_agg_strict json_object_agg_unique jsonb_object_agg jsonb_object_agg_strict jsonb_object_agg_unique max min string_agg sum corr
        covar_pop covar_samp regr_avgx regr_avgy regr_count regr_intercept regr_r2 regr_slope regr_sxx regr_sxy regr_syy stddev stddev_pop stddev_samp
        variance var_pop var_samp mode percentile_cont percentile_disc grouping rollup cube operator generate_series generate_subscripts bernoulli
        row_number rank dense_rank percent_rank cume_dist ntile lag lead first_value last_value nth_value

        current_catalog current_database current_query current_role current_schema current_schemas current_setting inet_client_addr inet_client_port
        inet_server_addr inet_server_port version system_user currval lastval to_regclass to_regcollation to_regnamespace to_regoper to_regoperator
        to_regproc to_regprocedure to_regrole to_regtype to_regtypemod format_type obj_description col_description shobj_description
        has_any_column_privilege has_column_privilege has_database_privilege has_foreign_data_wrapper_privilege has_function_privilege
        has_language_privilege has_largeobject_privilege has_parameter_privilege has_schema_privilege has_sequence_privilege has_server_privilege
        has_table_privilege has_tablespace_privilege has_type_privilege pg_has_role row_security_active acldefault aclexplode makeaclitem
        txid_current_if_assigned txid_current_snapshot txid_snapshot_xip txid_snapshot_xmax txid_snapshot_xmin txid_status txid_visible_in_snapshot
        lo_get mxid_age

        pg_backend_pid pg_blocking_pids pg_conf_load_time pg_current_logfile pg_my_temp_schema pg_is_other_temp_schema pg_jit_available
        pg_listening_channels pg_notification_queue_usage pg_postmaster_start_time pg_safe_snapshot_blocking_pids pg_trigger_depth pg_numa_available
        pg_collation_is_visible pg_conversion_is_visible pg_function_is_visible pg_opclass_is_visible pg_operator_is_visible pg_opfamily_is_visible
        pg_statistics_obj_is_visible pg_table_is_visible pg_ts_config_is_visible pg_ts_dict_is_visible pg_ts_parser_is_visible
        pg_ts_template_is_visible pg_type_is_visible pg_basetype pg_char_to_encoding pg_encoding_to_char pg_get_catalog_foreign_keys
        pg_get_constraintdef pg_get_expr pg_get_functiondef pg_get_function_arguments pg_get_function_identity_arguments pg_get_function_result
        pg_get_indexdef pg_get_keywords pg_get_partkeydef pg_get_partition_constraintdef pg_get_policydef pg_get_ruledef
        pg_get_serial_sequence pg_get_statisticsobjdef pg_get_triggerdef pg_get_userbyid pg_get_viewdef pg_get_object_address pg_get_acl
        pg_get_publication_tables pg_get_replica_identity_index pg_get_replication_slots pg_get_sequence_data pg_get_wal_replay_pause_state
        pg_get_wal_resource_managers pg_get_multixact_members pg_get_backend_memory_contexts pg_get_shmem_allocations pg_index_column_has_property
        pg_index_has_property pg_indexam_has_property pg_options_to_table pg_settings_get_flags pg_tablespace_databases pg_tablespace_location
        pg_typeof pg_describe_object pg_identify_object pg_identify_object_as_address pg_input_is_valid pg_input_error_info
        pg_current_xact_id_if_assigned pg_current_snapshot pg_snapshot_xip pg_snapshot_xmax pg_snapshot_xmin pg_visible_in_snapshot pg_xact_status
        pg_xact_commit_timestamp pg_xact_commit_timestamp_origin pg_last_committed_xact pg_control_checkpoint pg_control_init pg_control_recovery
        pg_control_system pg_current_wal_flush_lsn pg_current_wal_insert_lsn pg_current_wal_lsn pg_walfile_name pg_walfile_name_offset
        pg_split_walfile_name pg_wal_lsn_diff pg_is_in_recovery pg_last_wal_receive_lsn pg_last_wal_replay_lsn pg_last_xact_replay_timestamp
        pg_is_wal_replay_paused pg_column_size pg_column_compression pg_column_toast_chunk_id pg_database_size pg_indexes_size pg_relation_size
        pg_size_bytes pg_size_pretty pg_table_size pg_tablespace_size pg_total_relation_size pg_relation_filenode pg_relation_filepath
        pg_filenode_relation pg_collation_actual_version pg_collation_for pg_database_collation_actual_version pg_partition_tree
        pg_partition_ancestors pg_partition_root pg_relation_is_publishable pg_relation_is_updatable pg_column_is_updatable
        pg_sequence_last_value pg_sequence_parameters pg_show_all_settings pg_lock_status pg_prepared_xact pg_cursor pg_prepared_statement
        pg_stat_get_activity pg_stat_get_backend_activity pg_stat_get_backend_pid pg_stat_get_backend_idset pg_stat_get_live_tuples
        pg_stat_get_dead_tuples pg_stat_get_tuples_inserted pg_stat_get_tuples_updated pg_stat_get_tuples_deleted pg_stat_get_numscans
        pg_stat_get_last_vacuum_time pg_stat_get_last_autovacuum_time pg_stat_get_last_analyze_time pg_stat_get_last_autoanalyze_time
        pg_stat_get_mod_since_analyze pg_stat_get_progress_info pg_stat_get_wal_senders pg_stat_have_stats pg_stat_clear_snapshot
        pg_stat_get_db_stat_reset_time pg_stat_get_bgwriter_stat_reset_time pg_stat_get_checkpointer_stat_reset_time
        pg_stat_statements pg_stat_statements_info pg_buffercache_pages pg_buffercache_summary pg_buffercache_usage_counts pg_freespace
        pg_visibility pg_visibility_map pg_visibility_map_summary pg_check_visible pg_check_frozen pgstattuple pgstattuple_approx pgstatindex
        pgstatginindex pgstathashindex pg_relpages pgrowlocks

        digest hmac crypt gen_salt encrypt decrypt encrypt_iv decrypt_iv gen_random_bytes armor dearmor pgp_armor_headers pgp_key_id pgp_sym_encrypt
        pgp_sym_encrypt_bytea pgp_sym_decrypt pgp_sym_decrypt_bytea pgp_pub_encrypt pgp_pub_encrypt_bytea pgp_pub_decrypt pgp_pub_decrypt_bytea
        uuid_generate_v1 uuid_generate_v1mc uuid_generate_v3 uuid_generate_v4 uuid_generate_v5 uuid_nil uuid_ns_dns uuid_ns_url uuid_ns_oid uuid_ns_x500
        similarity show_limit show_trgm word_similarity strict_word_similarity unaccent soundex difference levenshtein levenshtein_less_equal
        metaphone dmetaphone dmetaphone_alt daitch_mokotoff akeys avals skeys svals hstore hstore_to_array hstore_to_json hstore_to_jsonb
        hstore_to_matrix exist defined subltree subpath nlevel lca ltree2text text2ltree icount idx sort sort_asc sort_desc uniq subarray intset
        earth ll_to_earth latitude longitude earth_distance earth_box cube_distance normal_rand system_rows system_time
        vector halfvec sparsevec l1_distance l2_distance inner_product cosine_distance hamming_distance jaccard_distance vector_dims vector_norm l2_norm
        l2_normalize binary_quantize subvector
        time_bucket time_bucket_ng time_bucket_gapfill locf interpolate first last histogram approximate_row_count hypertable_size
        hypertable_detailed_size hypertable_index_size chunks_detailed_size show_chunks

        gen_random_ulid unique_rowid cluster_logical_timestamp follower_read_timestamp experimental_follower_read_timestamp
        with_min_timestamp with_max_staleness if ifnull iferror iserror ifnan
        dateadd datediff getdate sysdate convert_timezone nvl nvl2 listagg median ratio_to_report approximate_percentile strtol regexp_instr len
        json_extract_path_text json_extract_array_element_text json_parse json_serialize is_valid_json is_valid_json_array charindex months_between
        add_months last_day next_day 
        """)).union(geometry)

    static let mysql = common.union(words("""
        abs acos adddate addtime aes_decrypt aes_encrypt any_value ascii asin atan atan2 avg bin bin_to_uuid binary bit_and bit_count bit_length bit_or
        bit_xor cast ceil ceiling char char_length character_length charset coalesce coercibility collation compress concat concat_ws connection_id
        conv convert convert_tz cos cot count crc32 cume_dist curdate current_date current_role current_time current_timestamp current_user
        curtime database date date_add date_format date_sub datediff day dayname dayofmonth dayofweek dayofyear degrees dense_rank distance elt etag exp
        export_set extract extractvalue field find_in_set first_value floor format format_bytes format_pico_time found_rows from_base64 from_days
        from_unixtime get_format greatest group_concat grouping gtid_subset gtid_subtract hex hour icu_version if ifnull inet_aton inet_ntoa inet6_aton
        inet6_ntoa insert instr interval is_free_lock is_ipv4 is_ipv4_compat is_ipv4_mapped is_ipv6 is_used_lock is_uuid isnull json_array
        json_array_append json_array_insert json_arrayagg json_contains json_contains_path json_depth json_extract json_insert json_keys json_length
        json_merge json_merge_patch json_merge_preserve json_object json_objectagg json_overlaps json_pretty json_quote json_remove json_replace
        json_schema_valid json_schema_validation_report json_search json_set json_storage_free json_storage_size json_table json_type json_unquote
        json_valid json_value lag last_day last_insert_id last_value lcase lead least left length ln localtime localtimestamp locate log log10 log2 lower
        lpad ltrim make_set makedate maketime max md5 microsecond mid min minute mod month monthname name_const now nth_value ntile nullif oct
        octet_length ord percent_rank period_add period_diff pi position pow power ps_current_thread_id ps_thread_id quarter quote radians rand
        random_bytes rank regexp_instr regexp_like regexp_replace regexp_substr repeat replace reverse right roles_graphml round row row_count
        row_number rpad rtrim schema sec_to_time second session_user sha sha1 sha2 sign sin soundex space sqrt statement_digest statement_digest_text
        std stddev stddev_pop stddev_samp str_to_date strcmp string_to_vector subdate substr substring substring_index subtime sum sysdate system_user
        tan time time_format time_to_sec timediff timestamp timestampadd timestampdiff to_base64 to_days to_seconds to_vector trim truncate ucase
        uncompress uncompressed_length unhex unix_timestamp updatexml upper user utc_date utc_time utc_timestamp uuid uuid_short uuid_to_bin
        validate_password_strength values var_pop var_samp variance vector_dim vector_to_string from_vector version week weekday weekofyear
        weight_string year yearweek columns against
        varchar decimal numeric dec float double real bit tinyint smallint mediumint int integer bigint nchar varbinary datetime national unsigned signed

        geomcollection geometrycollection linestring multilinestring multipoint multipolygon point polygon mbrcontains mbrcoveredby mbrcovers mbrdisjoint
        mbrequals mbrintersects mbroverlaps mbrtouches mbrwithin st_buffer_strategy st_pointatdistance st_swapxy st_latfromgeohash st_longfromgeohash
        st_latitude st_longitude st_distance_sphere st_validate st_aswkb st_aswkt

        password old_password encrypt encode decode des_encrypt des_decrypt json_detailed json_compact json_loose json_exists json_query json_normalize
        json_equals json_array_intersect json_object_to_array json_object_filter_keys json_key_value nvl nvl2 decode_oracle decode_histogram
        add_months months_between to_char to_date to_number chr sformat natural_sort_key kdf crc32c uuid_v4 uuid_v7 sys_guid median percentile_cont
        percentile_disc lastval column_create column_add column_get column_list column_exists column_json column_check column_delete vec_distance
        vec_distance_euclidean vec_distance_cosine vec_fromtext vec_totext
        tidb_version tidb_decode_key tidb_decode_plan tidb_is_ddl_owner tidb_parse_tso tidb_encode_sql_digest tidb_bounded_staleness
        tidb_row_checksum current_resource_group vitess_hash approx_count_distinct approx_percentile ilike
        vec_cosine_distance vec_l2_distance vec_l1_distance vec_negative_inner_product vec_dims vec_l2_norm vec_from_text vec_as_text fts_match_word
        mask_inner mask_outer mask_pan mask_pan_relaxed mask_ssn mask_iban mask_uuid mask_canada_sin mask_uk_nin mysql_query_attribute_string
        normalize_statement
        """)).union(geometry)

    private static let common = words("cast coalesce count sum avg min max treat")

    /// PostGIS and MySQL.
    private static let geometry = words("""
        geometry geography geometrytype st_3ddistance st_addpoint st_area st_asbinary st_asewkb st_asewkt st_asgeobuf st_asgeojson st_asgml st_askml st_asmvt
        st_asmvtgeom st_assvg st_astext st_astwkb st_azimuth st_boundary st_buffer st_buildarea st_centroid st_closestpoint st_clusterdbscan
        st_clusterkmeans st_clusterwithin st_collect st_concavehull st_contains st_containsproperly st_convexhull st_coorddim st_coveredby st_covers
        st_crosses st_delaunaytriangles st_difference st_dimension st_disjoint st_distance st_distancesphere st_distancespheroid st_dump st_dumppoints
        st_dumprings st_dwithin st_endpoint st_envelope st_equals st_estimatedextent st_expand st_extent st_exteriorring st_flipcoordinates
        st_force2d st_force3d st_frechetdistance st_generatepoints st_geogfromtext st_geogfromwkb st_geohash st_geometryn st_geometrytype
        st_geomfromewkb st_geomfromewkt st_geomfromgeohash st_geomfromgeojson st_geomfromtext st_geomfromwkb st_hausdorffdistance st_hexagongrid
        st_interiorringn st_intersection st_intersects st_isclosed st_iscollection st_isempty st_isring st_issimple st_isvalid st_isvaliddetail
        st_isvalidreason st_length st_length2d st_lineinterpolatepoint st_lineinterpolatepoints st_linelocatepoint st_linemerge st_linesubstring
        st_longestline st_m st_makeenvelope st_makeline st_makepoint st_makepolygon st_makevalid st_maxdistance st_memsize st_multi st_ndims st_npoints
        st_nrings st_numgeometries st_numinteriorring st_numinteriorrings st_numpoints st_orderingequals st_overlaps st_perimeter st_point
        st_pointfromgeohash st_pointfromtext st_pointfromwkb st_pointn st_pointonsurface st_polygon st_polyfromtext st_polygonfromtext
        st_polyfromwkb st_polygonize st_project st_reduceprecision st_relate st_reverse st_rotate st_scale st_segmentize st_setsrid st_shortestline
        st_simplify st_simplifypreservetopology st_snap st_snaptogrid st_split st_squaregrid st_srid st_startpoint st_subdivide st_summary
        st_symdifference st_tileenvelope st_touches st_transform st_translate st_unaryunion st_union st_voronoipolygons st_within st_x st_xmax st_xmin
        st_y st_ymax st_ymin st_z st_zmax st_zmin
        """)
}
