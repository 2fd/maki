extension PolicyFeatures {
    static let mysql: Self = [
        .delimiterLines, .describe, .binaryLogs, .valuesStatement, .tableStatement, .hints, .assignments, .valuesRow, .lockInShareMode,
        .procedureClause, .nextValue, .pipesAreOr, .unaccentedFunctionNames,
    ]
}

extension FunctionCatalog {
    /// MySQL, MariaDB, TiDB, Vitess and Aurora, their plugins, and the UDF libraries used in known attacks.
    static let mysql = FunctionCatalog([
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
    ], schemas: [], exceptions: "", safe: SafeFunctions.mysql, systemSchema: nil, syntaxWords: """
        BINARY DISTINCTROW DIV ESCAPE INDEX KEY MATCH OF PARTITION REGEXP RLIKE STRAIGHT_JOIN XOR
        """)
}
