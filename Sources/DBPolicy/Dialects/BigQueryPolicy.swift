extension PolicyFeatures {
    static let bigquery: Self = [.pipes, .functionPaths, .arrayLiterals, .withExpressions, .legacyMarker]
}

extension StatementHeads {
    /// `nil` for the statements that BigQuery has in common with the others.
    static func bigQuery(_ head: String) -> StatementHeads? {
        switch head {
        case "EXPORT": .init(message: "EXPORT writes data outside of BigQuery.", kind: .administration)
        case "UNDROP": .init(message: "UNDROP brings back a dataset.", kind: .schemaChange)
        case "GRAPH": .init(message: "This app does not check graph queries.", kind: .unknown)
        case "DECLARE", "SET", "BEGIN", "IF", "LOOP", "WHILE", "REPEAT", "FOR", "CASE", "RAISE", "RETURN", "BREAK", "LEAVE", "CONTINUE", "ITERATE", "EXECUTE", "CALL":
            .init(message: "\(head) is for scripts, which cannot be checked.", kind: .unknown)
        default: nil
        }
    }
}

extension FunctionCatalog {
    /// The functions of a user can be remote, or run Python with a connection to other services. The text cannot say it, so they are unknown:
    /// the driver has to look at them in the dry run (BQ-4).
    static let bigquery = FunctionCatalog([
        (.network, "external_query"),
        (.signedLinks, "external_object_transform"),
        (.graphs, "graph_table"),
        (.vectors, "vector_search"),
        (.earthEngine, "st_regionstats"),
        (.keyService, "dlp_key_chain"),
    ], prefixes: [], schemas: [
        (.models, "ai ml"),
        (.signedLinks, "obj"),
        (.processes, "bq"),
        // But for the ones of `safe`.
        (.keyService, "keys"),
    ], exceptions: "", safe: SafeFunctions.bigquery, systemSchema: nil, syntaxWords: """
        AGGREGATE CUBE EXTEND FOR IF INTERVAL MATCH_RECOGNIZE OPTIONS ORDINAL OVER PARTITION PATTERN PIVOT REPLACE ROLLUP SAFE_OFFSET SAFE_ORDINAL SETS
        STRUCT SYSTEM TABLESAMPLE UNNEST UNPIVOT WINDOW WITH
        """)
}

extension SafeFunctions {
    /// With the namespace of each one. A `ML` function is here only if it never sends anything to a model.
    static let bigquery = words("""
        abs acos acosh array array_agg array_avg array_concat array_concat_agg array_filter array_find array_find_all array_first array_first_n
        array_includes array_includes_all array_includes_any array_is_distinct array_last array_last_n array_length array_max array_min array_offset
        array_offsets array_remove_first array_remove_last array_reverse array_slice array_sum array_to_string array_transform array_zip asin asinh atan
        atan2 atanh avg cast cbrt ceil ceiling coalesce cos cosh cosine_distance cot coth csc csch count countif div euclidean_distance error
        exp floor generate_array generate_date_array generate_range_array generate_timestamp_array generate_uuid greatest ieee_divide iferror
        ifnull is_inf is_nan iserror least ln log log10 log1p mod nullif nullifzero parse_bignumeric parse_numeric pi pow power rand range_bucket round
        safe_add safe_cast safe_divide safe_multiply safe_negate safe_subtract sec sech sign sin sinh sqrt tan tanh trunc typeof zeroifnull

        any_value approx_count_distinct approx_quantiles approx_top_count approx_top_sum bit_and bit_count bit_or bit_xor corr covar_pop covar_samp
        cume_dist dense_rank first_value grouping lag last_value lead logical_and logical_or max max_by min min_by nth_value ntile percent_rank
        percentile_cont percentile_disc rank row_number stddev stddev_pop stddev_samp string_agg sum var_pop var_samp variance

        ascii byte_length char_length character_length chr code_points_to_bytes code_points_to_string collate concat contains_substr edit_distance
        ends_with format from_base32 from_base64 from_hex initcap instr left length lower lpad ltrim normalize normalize_and_casefold octet_length
        regexp_contains regexp_extract regexp_extract_all regexp_instr regexp_replace regexp_substr repeat replace reverse right rpad rtrim
        safe_convert_bytes_to_string soundex split starts_with strpos substr substring to_base32 to_base64 to_code_points to_hex translate trim unicode
        upper farm_fingerprint md5 sha1 sha256 sha512

        current_date current_datetime current_time current_timestamp date date_add date_bucket date_diff date_from_unix_date date_sub date_trunc
        datetime datetime_add datetime_bucket datetime_diff datetime_sub datetime_trunc extract format_date format_datetime format_time
        format_timestamp justify_days justify_hours justify_interval last_day make_interval parse_date parse_datetime parse_time parse_timestamp range
        range_contains range_end range_intersect range_overlaps range_sessionize range_start string time time_add time_diff time_sub time_trunc
        timestamp timestamp_add timestamp_bucket timestamp_diff timestamp_from_unix_micros timestamp_from_unix_millis timestamp_from_unix_seconds
        timestamp_micros timestamp_millis timestamp_seconds timestamp_sub timestamp_trunc unix_date unix_micros unix_millis unix_seconds

        bool float64 int64 bool_array float32 float64_array int64_array json_array json_array_append json_array_insert json_extract
        json_extract_array json_extract_scalar json_extract_string_array json_flatten json_keys json_object json_query json_query_array json_remove
        json_set json_strip_nulls json_type json_value json_value_array lax_bool lax_float64 lax_int64 lax_string parse_json string_array to_json
        to_json_string bytes numeric decimal bignumeric bigdecimal

        appends changes gap_fill search session_user text_analyze bag_of_words tf_idf deterministic_decrypt_bytes
        deterministic_decrypt_string deterministic_encrypt

        aead.decrypt_bytes aead.decrypt_string aead.encrypt hll_count.extract hll_count.init hll_count.merge hll_count.merge_partial keys.add_key_from_raw_bytes
        keys.keyset_from_json keys.keyset_length keys.keyset_to_json keys.new_keyset keys.rotate_keyset kll_quantiles.extract_float64
        kll_quantiles.extract_int64 kll_quantiles.extract_point_float64 kll_quantiles.extract_point_int64 kll_quantiles.init_float64
        kll_quantiles.init_int64 kll_quantiles.merge_float64 kll_quantiles.merge_int64 kll_quantiles.merge_partial kll_quantiles.merge_point_float64
        kll_quantiles.merge_point_int64 net.host net.ip_from_string net.ip_net_mask net.ip_to_string net.ip_trunc net.ipv4_from_int64
        net.ipv4_to_int64 net.public_suffix net.reg_domain net.safe_ip_from_string obj.make_ref

        ml.bag_of_words ml.bucketize ml.distance ml.feature_cross ml.hash_bucketize ml.imputer ml.label_encoder ml.lp_norm ml.max_abs_scaler
        ml.min_max_scaler ml.multi_hot_encoder ml.ngrams ml.normalizer ml.one_hot_encoder ml.polynomial_expand ml.quantile_bucketize
        ml.robust_scaler ml.standard_scaler ml.tf_idf ml.arima_coefficients ml.arima_evaluate ml.centroids ml.confusion_matrix ml.feature_importance
        ml.feature_info ml.global_explain ml.advanced_weights ml.principal_component_info ml.principal_components ml.roc_curve ml.training_info
        ml.trial_info ml.weights

        s2_cellidfrompoint s2_coveringcellids st_angle st_area st_asbinary st_asgeojson st_astext st_azimuth st_boundary st_boundingbox st_buffer
        st_bufferwithtolerance st_centroid st_centroid_agg st_closestpoint st_clusterdbscan st_contains st_convexhull st_coveredby st_covers
        st_difference st_dimension st_disjoint st_distance st_dump st_dwithin st_endpoint st_equals st_extent st_exteriorring st_geogfrom
        st_geogfromgeojson st_geogfromtext st_geogfromwkb st_geogpoint st_geogpointfromgeohash st_geohash st_geometrytype st_hausdorffdistance
        st_hausdorffdwithin st_interiorrings st_intersection st_intersects st_intersectsbox st_isclosed st_iscollection st_isempty st_isring st_length
        st_lineinterpolatepoint st_linelocatepoint st_linesubstring st_makeline st_makepolygon st_makepolygonoriented st_maxdistance st_npoints
        st_numgeometries st_numpoints st_perimeter st_pointn st_simplify st_snaptogrid st_startpoint st_touches st_union st_union_agg
        st_within st_x st_y
        """)
}
