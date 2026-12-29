import DBCore

/// What the arguments ask for, already checked.
struct Invocation: Sendable, Hashable {
    enum Action: Sendable, Hashable {
        /// `nil` is the overview.
        case help(CommandName?)
        case version
        case guide
        /// Serves an MCP client until it closes the standard input (MCP-1).
        case mcp
        /// Prints it.
        case skill
        case installSkill(SkillOptions)
        case status
        case connections
        case query(JobOptions, StatementSource)
        case schema(JobOptions, object: String?)
        case dump(JobOptions, DumpOptions)
        case restore(JobOptions, path: String, RestoreOptions)
    }

    var action: Action
    /// `nil` when the user did not choose one.
    var format: OutputFormat?
}

enum CommandName: String, Sendable, CaseIterable {
    case connections, query, schema, dump, restore, status, guide, skill, mcp
}

enum StatementSource: Sendable, Hashable {
    case text(String), file(String), standardInput
}

/// `json` has everything about a result. `jsonl` and `csv` have only the rows.
enum OutputFormat: String, Sendable, CaseIterable {
    case table, json, jsonl, csv
}

/// What is particular of `dump`.
struct DumpOptions: Sendable, Hashable {
    var output: String
    /// Instead of failing when there is a file with that name.
    var replacesFile = false
    var format: DumpFormat?
    var tables: [String]?
    var content = DumpContent.structureAndData
}

/// What is particular of `skill install`.
struct SkillOptions: Sendable, Hashable {
    /// `nil` is the usual one of the user.
    var folder: String?
    var replacesEdits = false
}

/// What everything that uses a connection has in common.
struct JobOptions: Sendable, Hashable {
    var connection: String
    var database: String?
    var reason: String?
    var rowLimit = AgentJob.defaultRowLimit
    /// `nil` is the usual one of the command.
    var timeout: Duration?
    /// Only for a query.
    var usesTransaction = true

    func job(_ operation: AgentJob.Operation) -> AgentJob {
        AgentJob(connection: connection, operation: operation, database: database, reason: reason, rowLimit: rowLimit, timeout: timeout, usesTransaction: usesTransaction)
    }
}
