import DBCore

enum HelpText {
    private static let cli = AppIdentity.cliName
    private static let app = AppIdentity.appName

    static func text(for command: CommandName?) -> String {
        switch command {
        case nil: overview
        case .connections: connections
        case .query: query
        case .schema: schema
        case .dump: dump
        case .restore: restore
        case .status: status
        case .guide: guide
        case .skill: skill
        }
    }

    private static let overview = """
        Query the connections of \(app) from a terminal. The user approves each request in the app.

        Usage: \(cli) <command> [options]

        Commands:
          connections                       List the connections that agents can use
          query <connection> <statement>    Run a statement
          schema <connection> [object]      List the tables, or describe one
          dump <connection> --output <path> Copy the database, or some tables, to a file
          restore <connection> <path>       Run everything that a dump has
          status                            Show the state of the app
          guide                             Print instructions for AI agents
          skill [install]                   Print the same as a skill, or install it for them

        Options:
          -h, --help    Show this help, or the help of a command
          --version     Show the version

        Exit codes:
        \(ExitCodeEntry.all.map { "  \($0.code)  \($0.meaning)" }.joined(separator: "\n"))
          128 + n  Stopped by the signal n. Without an error message, treat it as 7

        Data goes to the standard output. Progress and errors go to the standard error.

        """

    private static let connections = """
        List the connections that agents can use, without hosts or credentials. The engine says the language of the statements, and
        the service how it is reached: Cloudflare D1 and Turso have the engine sqlite.

        Usage: \(cli) connections [options]

        Options:
        \(format)

        """

    private static let query = """
        Run a statement. It runs only after the user approves it in \(app).

        Usage:
          \(cli) query <connection> '<statement>' [options]
          \(cli) query <connection> --file <path> [options]
          \(cli) query <connection> - [options]

        The connection is an alias or a name from “\(cli) connections”. “-” reads the statement from the standard input.

        Options:
          --file <path>        Read the statement from a file, up to \(FrameChannel.maximumFrame / 1024 / 1024) MB
        \(jobOptions)
        \(format)

        JSON output has columns, rows, rowCount, truncated and durationMs. Depending on the statement it also has affectedRows, rowsRead,
        command and notices. If two columns have the same name, the second one is name_2. Several statements give a list.
        The formats jsonl and csv have only the rows.

        BigQuery, Cloudflare D1 and Turso charge for what a statement reads. rowsRead says how much it was in D1 and, for changes, in Turso. BigQuery
        says it before anything runs: the user sees the data and the cost, and a statement over the limit of the connection is refused without
        asking. In BigQuery a LIMIT does not make it read less.

        """

    private static let schema = """
        List the tables, views or collections of a connection, or describe one: its columns, indexes and foreign keys.
        The user approves it in \(app).

        Usage: \(cli) schema <connection> [object] [options]

        The object is a name or schema.name. In BigQuery it is dataset.table.

        Options:
        \(jobOptions)
        \(format)

        In JSON the description of an object is a list of results. The field “command” names each one.

        """

    private static let dump = """
        Copy a database, or some of its tables, views or collections, to a new file. It only reads. The user approves it in
        \(app).

        Usage: \(cli) dump <connection> --output <path> [options]

        Options:
          --output <path>      The file to write. While it is not complete its name ends in .partial
          --table <name>       Only this table, view or collection. Repeat it for more. Default: the whole database
          --structure-only     Without the data
          --data-only          Without the structure
          --format <format>    PostgreSQL: custom, for pg_restore, or sql. SQLite files: db or sql. The first one is the default
          --force              Replace the file if there is one
        \(transferOptions)
          -h, --help           Show this help

        MySQL, Cloudflare D1 and Turso dumps are .sql files, MongoDB ones are archives of mongodump, and only \(app) reads the ones of Redis.
        Memcached and BigQuery have no dumps.

        \(transferOutput)
        If it fails or is stopped, no file is left.

        """

    private static let restore = """
        Run everything that a dump has in a database. The connection needs Read & write access. The user sees what the file has, and
        approves it in \(app). The dump has to be of the same engine.

        Usage: \(cli) restore <connection> <path> [options]

        Options:
          --replace-existing   Delete what the dump has before creating it. In Redis, replace the keys that exist
          --keep-ownership     Restore owners and privileges too. Their roles must exist
        \(transferOptions)
        \(format)

        \(transferOutput)
        A SQLite file and Cloudflare D1 undo a restore that fails, and so does PostgreSQL, unless the file has statements that do not allow it.
        Turso can keep a part of it. The other engines keep what was restored until then.

        """

    private static let transferOptions = """
          --reason <text>      Why you need it. The user reads it before approving
          --database <name>    Use another database of the same server
          --timeout <seconds>  Stop it after this time, without the approval. Default: no limit
        """

    private static let transferOutput = """
        The output is text in a terminal, and JSON elsewhere. It has path, format, bytes, objects, items and warnings. Items are rows, documents
        or keys, and null means that nobody counted them. The warnings say what was left out.
        """

    private static let status = """
        Show if the app is locked or paused, and how many requests wait for the user. It never opens the app nor asks anything:
        if the app is closed, the exit code is \(AgentErrorCode.appNotRunning.exitCode).

        Usage: \(cli) status [options]

        Options:
        \(format)

        """

    private static let guide = """
        Print instructions for AI agents. They are the ones of the skill, for agents that do not have it.

        Usage: \(cli) guide

        """

    private static let skill = """
        Print the skill that teaches AI agents to use \(cli), or install it. The app does not have to be open.

        Usage:
          \(cli) skill
          \(cli) skill install [options]

        It is installed in ~/.agents/skills/\(AgentSkill.name), with a link in ~/.claude/skills for Claude Code. Install it again after an update
        of \(app). A file that you edited stays, and so does everything that \(cli) did not install.

        Options:
          --dir <folder>       Install it in this folder of skills instead, such as .claude/skills in a project
          --force              Replace the file that \(cli) installed, although it was edited
          -h, --help           Show this help

        """

    private static let jobOptions = """
          --reason <text>      Why you need it. The user reads it before approving
          --database <name>    Use another database of the same server
          --limit <rows>       Most rows to return. Default: \(AgentJob.defaultRowLimit)
          --timeout <seconds>  Time for the statement, without the approval. Default: \(seconds(AgentJob.defaultTimeout)), at most \(seconds(AgentJob.maximumTimeout))
        """

    private static let format = """
          --format <format>    \(OutputFormat.allCases.map(\.rawValue).joined(separator: ", ")). Default: table in a terminal, json elsewhere
          -h, --help           Show this help
        """

    private static func seconds(_ duration: Duration) -> Int { Int(duration / .seconds(1)) }
}
