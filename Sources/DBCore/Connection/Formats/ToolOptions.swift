import Foundation

/// The options of each tool that say how to connect, and the ones whose value has to be skipped to find the rest.
extension ToolCommand {
    static let tools: [String: Tool] = {
        let psql = postgres.adding(skipped: """
            -c -f -F -L -o -P -R -T -v --command --file --field-separator --log-file --output --pset --record-separator --table-attr --set --variable
            """)
        let dump = postgres.adding(skipped: """
            -E -f -F -j -n -N -S -t -T -Z -e -I -L -P --encoding --file --format --jobs --schema --exclude-schema --superuser --table --exclude-table \
            --compress --extension --role --section --snapshot --exclude-table-data --lock-wait-timeout --use-list --index --function --trigger
            """)
        let mongoDump = Tool(engine: .mongodb, options: mongo, asksForPassword: true)
        let shell = Tool(engine: .mongodb, options: mongo, positions: [.address], asksForPassword: true, skipsUnknown: true)
        let mysqlClient = Tool(engine: .mysql, options: mysql, positions: [.database])
        let redisClient = Tool(engine: .redis, options: redis)
        return [
            "psql": Tool(engine: .postgres, options: psql, positions: [.address, .user]), "pgcli": Tool(engine: .postgres, options: psql, positions: [.address, .user]),
            "pg_dump": Tool(engine: .postgres, options: dump, positions: [.address]), "pg_dumpall": Tool(engine: .postgres, options: dump),
            "pg_restore": Tool(engine: .postgres, options: dump),
            "mysql": mysqlClient, "mariadb": mysqlClient, "mysqldump": mysqlClient, "mariadb-dump": mysqlClient,
            "mongosh": shell, "mongo": shell, "mongodump": mongoDump, "mongorestore": mongoDump, "mongoexport": mongoDump, "mongoimport": mongoDump,
            "redis-cli": redisClient, "valkey-cli": redisClient,
            "sqlite3": Tool(engine: .sqlite, options: ["-readonly": .flag("mode", "ro")].adding(skipped: """
                -cmd -init -separator -newline -nullvalue -maxsize -mmap -lookaside -pagecache -vfs -heap
                """), positions: [.address]),
        ]
    }()

    private static let postgres: [String: Meaning] = [
        "-h": .host, "--host": .host, "-p": .port, "--port": .port, "-U": .user, "--username": .user, "-d": .address, "--dbname": .address,
        "-W": .prompt, "--password": .prompt,
    ]

    private static let mysql: [String: Meaning] = [
        "-h": .host, "--host": .host, "-P": .port, "--port": .port, "-u": .user, "--user": .user, "-p": .attachedPassword, "--password": .attachedPassword,
        "--password1": .attachedPassword, "-D": .database, "--database": .database, "-S": .parameter("socket"), "--socket": .parameter("socket"),
        "--ssl-mode": .parameter("ssl-mode"), "--ssl-ca": .parameter("ssl-ca"), "--ssl-cert": .parameter("ssl-cert"), "--ssl-key": .parameter("ssl-key"),
        "--ssl-capath": .parameter("ssl-capath"), "--ssl-crl": .parameter("ssl-crl"), "--ssl-crlpath": .parameter("ssl-crlpath"), "--tls-version": .parameter("tls-version"),
        "--ssl": .flag("ssl-mode", "REQUIRED"), "--skip-ssl": .flag("ssl-mode", "DISABLED"), "--disable-ssl": .flag("ssl-mode", "DISABLED"),
        "--ssl-verify-server-cert": .flag("ssl-mode", "VERIFY_IDENTITY"),
    ].adding(skipped: """
        -e -r -w --execute --default-auth --default-character-set --protocol --connect-timeout --init-command --plugin-dir --login-path --defaults-file \
        --defaults-extra-file --defaults-group-suffix --prompt --delimiter --max-allowed-packet --net-buffer-length --server-public-key-path \
        --tls-ciphersuites --ssl-cipher --result-file --where --ignore-table
        """)

    private static let mongo: [String: Meaning] = {
        var options: [String: Meaning] = [
            "-h": .host, "--host": .host, "--port": .port, "-u": .user, "--username": .user, "-p": .password, "--password": .password, "--uri": .address,
            "-d": .database, "--db": .database, "--authenticationDatabase": .parameter("authSource"), "--authenticationMechanism": .parameter("authMechanism"),
            "--tls": .flag("tls", "true"), "--ssl": .flag("tls", "true"), "--tlsInsecure": .flag("tlsInsecure", "true"),
            "--retryWrites": .parameter("retryWrites"), "--readPreference": .parameter("readPreference"),
            // Only the login with AWS has it.
            "--awsIamSessionToken": .flag("authMechanism", "MONGODB-AWS"),
        ]
        for (name, old) in [("CAFile", "CAFile"), ("CertificateKeyFile", "PEMKeyFile"), ("CertificateKeyFilePassword", "PEMKeyPassword"), ("CRLFile", "CRLFile")] {
            (options["--tls\(name)"], options["--ssl\(old)"]) = (.parameter("tls\(name)"), .parameter("tls\(name)"))
        }
        for name in ["AllowInvalidCertificates", "AllowInvalidHostnames"] {
            (options["--tls\(name)"], options["--ssl\(name)"]) = (.flag("tls\(name)", "true"), .flag("tls\(name)", "true"))
        }
        // `skipsUnknown` would take the next word as theirs.
        for name in ["--quiet", "--norc", "--nodb", "--shell", "--verbose", "--apiStrict", "--apiDeprecationErrors", "--gzip", "--drop", "--oplog", "--dryRun"] {
            options[name] = .ignored
        }
        return options.adding(skipped: """
            -c -f -j -o -q --apiVersion --eval --file --out --collection --query --queryFile --nsInclude --nsExclude --nsFrom --nsTo \
            --numParallelCollections --type --fields
            """)
    }()

    private static let redis: [String: Meaning] = [
        "-h": .host, "-p": .port, "-a": .password, "--pass": .password, "--askpass": .prompt, "--user": .user, "-n": .database, "-u": .address, "-s": .host,
        "--tls": .flag("tls", "true"), "--insecure": .flag("ssl_cert_reqs", "none"), "--cacert": .parameter("ssl_ca_certs"), "--cacertdir": .parameter("ssl_ca_path"), "--cert": .parameter("ssl_certfile"),
        "--key": .parameter("ssl_keyfile"),
    ].adding(skipped: "-r -i -d -D --sni --pipe-timeout --eval --rdb --functions-rdb")
}

extension [String: ToolCommand.Meaning] {
    fileprivate func adding(skipped names: String) -> Self {
        merging(names.split(separator: " ").map { (String($0), .skipped) }) { known, _ in known }
    }
}
