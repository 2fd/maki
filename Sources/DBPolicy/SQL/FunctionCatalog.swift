import DBCore

/// What makes a function forbidden in read-only. A `READ ONLY` transaction does not stop most of these.
enum FunctionEffect {
    case sequence, largeObject, files, network, processes, locks, wait, settings, replication, maintenance, catalog, messages
    /// Runs SQL, or another language, from a string that this policy cannot see.
    case hiddenCode

    var message: String {
        switch self {
        case .sequence: "advances a sequence or a counter."
        case .largeObject: "changes large objects."
        case .files: "accesses files on the server."
        case .network: "connects to other systems."
        case .processes: "controls the server or other sessions."
        case .locks: "takes or releases locks."
        case .wait: "makes the server wait."
        case .settings: "changes settings."
        case .replication: "controls replication or backups."
        case .maintenance: "runs maintenance on the server."
        case .catalog: "changes database objects."
        case .messages: "sends messages to other sessions."
        case .hiddenCode: "runs code from a text."
        }
    }

    var kind: StatementKind {
        switch self {
        case .wait: .read
        case .sequence, .largeObject: .write
        case .catalog: .schemaChange
        case .files, .network, .processes, .locks, .settings, .replication, .maintenance, .messages: .administration
        case .hiddenCode: .unknown
        }
    }
}

/// Built-in and extension functions of an engine, in lowercase. What is in no list is allowed with a warning.
struct FunctionCatalog {
    private let names: [String: FunctionEffect]
    private let prefixes: [(prefix: String, effect: FunctionEffect)]
    /// Schemas where every function has effects.
    private let schemas: [String: FunctionEffect]
    /// Names that a prefix would refuse by mistake.
    private let exceptions: Set<String>
    /// Known to have no effects.
    let safe: Set<String>

    static func of(_ dialect: SQLDialect) -> FunctionCatalog { dialect == .postgres ? postgres : mysql }

    func effect(of name: String, schema: String?) -> FunctionEffect? {
        if let effect = names[name] { return effect }
        if let schema, let effect = schemas[schema] { return effect }
        if exceptions.contains(name) { return nil }
        if let match = prefixes.first(where: { name.utf8.starts(with: $0.prefix.utf8) }) { return match.effect }
        // `pg_stat_get_db_stat_reset_time` only tells when it was.
        if name.hasPrefix("pg_stat_get_"), name.hasSuffix("_stat_reset_time") { return nil }
        // `pg_stat_statements_reset`, `pg_stat_kcache_reset`, `pg_qualstats_reset`, …
        return name.utf8.starts(with: "pg_".utf8) && name.contains("_reset") ? .maintenance : nil
    }

    private init(_ names: [(FunctionEffect, String)], prefixes: [(FunctionEffect, String)], schemas: [(FunctionEffect, String)], exceptions: String,
                 safe: Set<String>) {
        func expanded(_ list: [(FunctionEffect, String)]) -> [(String, FunctionEffect)] {
            list.flatMap { effect, text in words(text).map { ($0, effect) } }
        }
        self.names = Dictionary(expanded(names)) { first, _ in first }
        self.prefixes = expanded(prefixes).map { (prefix: $0.0, effect: $0.1) }
        self.schemas = Dictionary(expanded(schemas)) { first, _ in first }
        self.exceptions = words(exceptions)
        self.safe = safe
    }

    // MARK: PostgreSQL

    /// PostgreSQL, its contrib modules, common extensions, and the services and engines that share the protocol.
    private static let postgres = FunctionCatalog([
        (.sequence, "nextval setval pg_nextoid pg_current_xact_id txid_current"),
        (.largeObject, "lowrite"),
        (.files, """
            pg_stat_file pg_logdir_ls xslt_process read_parquet read_csv read_csv_auto read_json read_json_auto read_ndjson iceberg_scan delta_scan
            load_labels_from_file load_edges_from_file
            """),
        (.network, """
            http table_import_from_s3 query_export_to_s3 ml_predict_row postgres_fdw_disconnect postgres_fdw_disconnect_all oracle_execute jdbc_exec
            """),
        (.processes, """
            pg_reload_conf pg_promote change_query_priority change_session_priority change_user_priority yb_cancel_transaction
            """),
        (.settings, "set_config set_limit"),
        (.replication, "pg_export_snapshot"),
        (.messages, "pg_notify"),
        (.maintenance, "pg_prewarm pg_stat_force_next_flush gin_clean_pending_list pg_import_system_collations pg_extension_config_dump pg_stop_making_pinned_objects"),
        (.hiddenCode, """
            ts_stat ts_rewrite connectby xpath_table cypher exec exec_sql execute execute_sql run_sql sql_exec run_command eval
            lives_ok throws_ok throws_like throws_matching throws_ilike throws_imatching performs_ok performs_within results_eq results_ne
            set_eq set_ne set_has set_hasnt bag_eq bag_ne bag_has bag_hasnt row_eq runtests do_tap
            """),
        (.catalog, """
            create_secret update_secret create_graph drop_graph addgeometrycolumn dropgeometrycolumn dropgeometrytable updategeometrysrid
            populate_geometry_columns postgis_extensions_upgrade st_createoverview addrasterconstraints droprasterconstraints addoverviewconstraints
            dropoverviewconstraints create_hypertable create_distributed_hypertable add_dimension set_chunk_time_interval set_number_partitions
            drop_chunks move_chunk copy_chunk reorder_chunk compress_chunk decompress_chunk recompress_chunk attach_tablespace detach_tablespace
            detach_tablespaces add_job alter_job delete_job run_job add_data_node delete_data_node attach_data_node detach_data_node
            add_retention_policy remove_retention_policy add_compression_policy remove_compression_policy add_reorder_policy remove_reorder_policy
            add_continuous_aggregate_policy remove_continuous_aggregate_policy add_columnstore_policy create_distributed_table
            create_distributed_table_concurrently create_reference_table undistribute_table alter_distributed_table alter_columnar_table_set
            alter_columnar_table_reset truncate_local_data_after_distributing_table rebalance_table_shards replicate_table_shards
            isolate_tenant_to_new_shard start_metadata_sync_to_node stop_metadata_sync_to_node master_run_on_worker master_add_node
            master_remove_node master_create_distributed_table master_modify_multiple_shards create_parent undo_partition run_maintenance
            """),
    ], prefixes: [
        (.largeObject, "lo_"),
        (.files, "pg_read_ pg_ls_ pg_file_"),
        (.network, "dblink http_ curl_ aws_ azure_ google_"),
        (.processes, """
            pg_terminate_ pg_cancel_ pg_log_ pg_rotate_ pg_set_ pg_clear_ pg_restore_ aurora_inject_ pg_background_ binary_upgrade_
            """),
        (.locks, "pg_advisory_ pg_try_advisory_"),
        (.wait, "pg_sleep"),
        (.replication, """
            pg_replication_origin_ pg_replication_slot pg_logical_ pg_create_ pg_drop_ pg_copy_ pg_switch_ pg_start_ pg_stop_ pg_backup_
            pg_wal_replay_ pg_xlog_replay_ pg_sync_
            """),
        (.maintenance, """
            pg_stat_reset pg_truncate_ pg_buffercache_evict pg_buffercache_mark heap_force_ brin_summarize_ brin_desummarize_ autoprewarm_ citus_
            """),
        (.hiddenCode, """
            query_to_xml cursor_to_xml table_to_xml schema_to_xml database_to_xml crosstab pgr_ _pgr_ run_command_on_
            """),
    ], schemas: [
        (.network, """
            net aws_lambda aws_s3 aws_ml aws_comprehend aws_sagemaker aws_bedrock azure_storage azure_ai azure_openai azure_cognitive azure_ml
            google_ml utl_http utl_smtp utl_mail utl_tcp amqp ai
            """),
        (.files, "utl_file"),
        (.processes, "cron pgagent timetable crdb_internal dbms_job dbms_scheduler"),
        (.messages, "pgmq dbms_alert dbms_pipe"),
        (.locks, "dbms_lock"),
        (.replication, "pglogical bdr spock"),
        (.maintenance, "repack squeeze partman apg_plan_mgmt"),
        (.hiddenCode, "graphql graphql_public supabase_functions dbms_sql duckdb pgtle pgml sqlj"),
    ], exceptions: """
        lo_get citus_version citus_table_size citus_relation_size citus_total_relation_size pgr_version
        """, safe: SafeFunctions.postgres)

    // MARK: MySQL

    /// MySQL, MariaDB, TiDB, Vitess and Aurora, their plugins, and the UDF libraries used in known attacks.
    private static let mysql = FunctionCatalog([
        (.sequence, "nextval setval"),
        (.files, "load_file"),
        (.wait, "sleep benchmark master_pos_wait source_pos_wait master_gtid_wait wsrep_sync_wait_upto_gtid"),
        (.locks, "get_lock release_lock release_all_locks service_release_locks"),
        (.processes, """
            sys_exec sys_eval sys_get sys_set sys_bineval do_system cmdshell shell backshell reverse_shell downloader open3389 killprocess
            regread regwrite regwritek regdelete regdeletek exec
            """),
        (.maintenance, "load_rewrite_rules flush_rewrite_rules gen_dictionary_load gen_dictionary_drop"),
        (.hiddenCode, "mroonga_command ml_generate ml_generate_table execute_sql exec_sql run_sql eval"),
    ], prefixes: [
        (.network, "memc_ http_ curl_ lambda_ aws_ spider_"),
        (.wait, "wait_"),
        (.locks, "service_get_ version_tokens_"),
        (.replication, "group_replication_ asynchronous_connection_failover_"),
        (.settings, "keyring_ audit_ set_firewall_ mysql_firewall_ read_firewall_ firewall_group_ masking_dictionar"),
    ], schemas: [], exceptions: "", safe: SafeFunctions.mysql)
}
