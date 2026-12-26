import DBCore

/// What makes a function forbidden in read-only. A `READ ONLY` transaction does not stop most of these.
enum FunctionEffect {
    case sequence, largeObject, files, network, processes, locks, wait, settings, replication, maintenance, catalog, messages
    /// Runs SQL, or another language, from a string that this policy cannot see.
    case hiddenCode
    /// Of SQLite, which has no server.
    case localFiles, nativeCode, rawPages, searchIndex, otherStatements, logs
    /// Of BigQuery.
    case models, vectors, earthEngine, keyService, signedLinks, graphs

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
        case .localFiles: "accesses files outside of the database."
        case .nativeCode: "can run native code."
        case .rawPages: "shows the raw pages of the file, where deleted rows can still be."
        case .searchIndex: "rewrites the index of a full-text table."
        case .otherStatements: "shows the statements of others in the same connection."
        case .logs: "writes to a log."
        case .models: "can send data to a model, which is paid apart."
        case .vectors: "can send what it looks for to a model, which is paid apart. Look for a list of numbers instead: query_value => [0.1, 0.2]."
        case .earthEngine: "runs in Earth Engine, which is paid apart and has no limit here."
        case .keyService: "asks the service of keys of Google, which is paid apart."
        case .signedLinks: "gives access to files outside of BigQuery."
        case .graphs: "runs a graph query, which this app does not check."
        }
    }

    /// Only these are known to delete nothing.
    var action: AgentAction {
        switch self {
        case .sequence, .wait: .update
        default: .delete
        }
    }

    var kind: StatementKind {
        switch self {
        case .wait: .read
        case .sequence, .largeObject, .searchIndex: .write
        case .catalog: .schemaChange
        case .files, .network, .processes, .locks, .settings, .replication, .maintenance, .messages, .localFiles, .nativeCode, .rawPages, .otherStatements, .logs,
             .models, .vectors, .earthEngine, .keyService, .signedLinks: .administration
        case .hiddenCode, .graphs: .unknown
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
    /// Where the functions of the server are, if a call can say it. A function with the same name in any other schema is of somebody else.
    let systemSchema: String?
    /// Reserved words of this dialect that can come right before a parenthesis without being a function.
    let syntaxWords: Set<String>
    /// Tables of the server that do something when they are read.
    let tables: [String: FunctionEffect]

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


    init(_ names: [(FunctionEffect, String)], prefixes: [(FunctionEffect, String)], schemas: [(FunctionEffect, String)], exceptions: String,
         safe: Set<String>, systemSchema: String?, syntaxWords: String, tables: [(FunctionEffect, String)] = []) {
        func expanded(_ list: [(FunctionEffect, String)]) -> [(String, FunctionEffect)] {
            list.flatMap { effect, text in words(text).map { ($0, effect) } }
        }
        self.names = Dictionary(expanded(names)) { first, _ in first }
        self.prefixes = expanded(prefixes).map { (prefix: $0.0, effect: $0.1) }
        self.schemas = Dictionary(expanded(schemas)) { first, _ in first }
        self.exceptions = words(exceptions)
        self.safe = safe
        self.systemSchema = systemSchema
        self.syntaxWords = words(syntaxWords)
        self.tables = Dictionary(expanded(tables)) { first, _ in first }
    }
}
