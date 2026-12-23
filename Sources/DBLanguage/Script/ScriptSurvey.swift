import DBCore

/// Gathers what matters of a script, item by item, in bounded memory. The rules of each engine are in its extension.
struct ScriptSurvey {
    /// What the rules see of a statement.
    struct Statement {
        let line: Int
        let outline: StatementOutline
        var subject: StatementSubject
        var verb: String { subject.verb }
        var kind: String { subject.kind }
        var name: String { subject.name.joined(separator: ".") }
    }

    let dialect: SQLDialect
    var isDestructive = false
    /// The one that the file creates or chooses first.
    private var database: String?
    private var objects: [String] = []
    private var knownObjects: Set<String> = []
    private var hasMoreObjects = false
    private var refusals = ScriptNotices()
    private var blockers = ScriptNotices()
    private var warnings = ScriptWarnings()
    var effects: ScriptEffects
    var code = ScriptCode()
    /// The file creates one, and not only for some servers. Then the server is MariaDB, or the restore stops there.
    private(set) var hasSequence = false
    private(set) var quoting: QuotingTracker
    private var unfinishedLine: Int?

    /// More tables than any real database. Without a limit, a file could fill the memory with names.
    private static let maximumObjects = 50_000

    init(dialect: SQLDialect) {
        self.dialect = dialect
        effects = ScriptEffects(dialect: dialect)
        quoting = QuotingTracker(dialect: dialect)
    }

    mutating func observe(_ item: SQLScriptItem) throws {
        switch item {
        case .statement(let statement), .copy(let statement):
            // The connection speaks UTF-8. MySQL takes any bytes, because its dumps have binary values.
            if dialect.has(.textScripts) { try statement.checkText() }
            if let reason = statement.refusalReason { refusals.add(reason, line: statement.line) }
            if !statement.isTerminated { unfinishedLine = statement.line }
            quoting.observe(statement.readings.main)
            let readings = statement.readings.all.map { Statement(line: statement.line, outline: $0, subject: StatementSubject($0, dialect: dialect)) }
            let isInternal = dialect.has(.internalTables) && readings.first?.isOfSQLite == true
            if !isInternal, let relation = statement.relation { addObject(relation) }
            for reading in readings {
                switch dialect {
                case .postgres: applyPostgresRules(to: reading)
                case .mysql: applyMySQLRules(to: reading)
                case .sqlite: applySQLiteRules(to: reading)
                case .bigquery: break
                }
            }
            if isInternal { return }
            if dialect.has(.sequencesInSomeServers), let first = readings.first, first.verb == "CREATE", first.kind == "SEQUENCE", !statement.readings.hasVersions { hasSequence = true }
            followEffects(of: readings)
        case .clientCommand(let command):
            if let reason = command.refusalReason { refusals.add(reason.forDisplay, line: command.line) }
        case .copyData, .copyEnd: break
        }
    }

    private mutating func addObject(_ name: String) {
        guard !knownObjects.contains(name) else { return }
        guard objects.count < Self.maximumObjects else { return hasMoreObjects = true }
        knownObjects.insert(name)
        objects.append(name.forDisplay)
    }

    // MARK: For the rules

    mutating func note(_ statement: Statement, _ topic: ScriptWarnings.Topic, _ sentence: String) {
        add("\(statement.subject.summary.forDisplay) \(sentence)", about: topic, statement)
    }

    mutating func add(_ text: String, about topic: ScriptWarnings.Topic, _ statement: Statement) { warnings.add(text, about: topic, line: statement.line) }

    mutating func block(_ statement: Statement) {
        let summary = statement.subject.summary.forDisplay
        blockers.add(summary, line: statement.line)
        // Where a restore cannot be undone anyway, it does not matter.
        if dialect.has(.restoresInTransaction), !SQLScriptInspection.isLeftOut(": \(summary)") {
            note(statement, .transaction, "does not work inside a transaction. If the restore fails, part of it will stay.")
        }
    }

    mutating func noteDatabase(_ statement: Statement) {
        if database == nil, statement.verb != "DROP", !statement.name.isEmpty { database = statement.name.forDisplay }
        note(statement, .databases, "is about a database by its name, which can be another one than the one of the restore.")
    }

    /// A dump has the rows themselves. A query can read anything, and call any function.
    mutating func noteQueries(_ statement: Statement) {
        // `CREATE TABLE a AS EXECUTE b`, `INSERT INTO a TABLE b`
        let start = statement.verb == "CREATE" ? "AS" : "TABLE"
        if statement.outline.tokens.contains(where: { $0.keyword == start }) || statement.outline.words.contains("SELECT") {
            note(statement, .code, "saves the result of a query.")
        }
    }

    /// - Parameter usual: Functions of the server that a dump can call there.
    mutating func noteCalls(_ statement: Statement, except usual: Set<String> = []) {
        for call in statement.outline.calls where !usual.contains(call.uppercased()) { note(statement, Self.topic(ofCallTo: call), "calls the function \(call.forDisplay).") }
        if statement.outline.hasMoreCalls { note(statement, .languages, "calls more functions than this app reads.") }
    }

    /// The rows of a dump are for tables that it creates, so it has no reason to write over any.
    mutating func noteChanges(_ statement: Statement) {
        isDestructive = true
        note(statement, .changes, "changes rows that already exist, which is not usual in a dump.")
    }

    mutating func noteUnusual(_ statement: Statement) {
        let topic: ScriptWarnings.Topic = switch statement.verb {
        case "DELETE": .changes
        case "SELECT": statement.outline.calls.map(Self.topic).first { $0 != .code } ?? Self.topic(ofCallTo: statement.subject.name.last ?? "")
        case "ANALYZE", "CALL", "EXECUTE", "EXPLAIN", "PREPARE", "WITH": hidesChanges(statement) ? .changes : .code
        default: .unusual
        }
        note(statement, topic, "is not usual in a dump.")
    }

    private static func topic(ofCallTo function: String) -> ScriptWarnings.Topic {
        let name = function.lowercased().filter { $0 != "\"" && $0 != "`" }
        if ["load_file", "lo_export", "lo_import", "pg_stat_file"].contains(name) || name.hasPrefix("pg_ls_") || name.hasPrefix("pg_read_") { return .files }
        return name.hasPrefix("dblink") ? .servers : .code
    }

    /// `WITH old AS (…) DELETE …`, `EXPLAIN ANALYZE UPDATE …`, `COPY (DELETE …) TO stdout`
    func hidesChanges(_ statement: Statement) -> Bool {
        let canHide = ["EXPLAIN", "PREPARE", "WITH"].contains(statement.verb) || (statement.verb == "COPY" && statement.subject.name.isEmpty)
            || (dialect.has(.analyzeStatement) && statement.verb == "ANALYZE" && Self.analyzesStatement(statement.outline))
        return canHide && !statement.outline.words.isDisjoint(with: ["DELETE", "MERGE", "UPDATE"])
    }

    // MARK: Result

    /// What the reading of a whole file gives. Its warnings are apart, because a file can have two readings.
    struct Result {
        /// Without the warnings that are in `warnings`.
        var inspection: SQLScriptInspection
        var warnings: ScriptWarnings
    }

    func result(from origin: ScriptOrigin, engine: Engine?) -> Result {
        var first = refusals.texts, warnings = warnings
        if origin.isCut || unfinishedLine != nil {
            first.append(unfinishedLine.map { "Line \($0): the last statement does not end. The file may be cut." }
                ?? "The file does not have the comment that its tool writes at the end. It may be cut.")
        }
        if hasMoreObjects { first.append("The file has more than \(Self.maximumObjects) tables and views. Only the first ones are in the list.") }
        effects.addWarnings(to: &warnings)
        let runsOwnCode = code.addWarnings(to: &warnings), isDestructive = isDestructive || runsOwnCode
        let dump = DumpInspection(format: .sql, engine: engine, source: origin.source, database: origin.database ?? database, objects: objects,
                                  isDestructive: isDestructive, warnings: first, canReplace: engine?.replacesExisting(with: .sql) != false || isDestructive, addsRows: effects.addsRows,
                                  replacement: effects.replacement)
        let inspection = SQLScriptInspection(dump: dump, refusals: refusals.texts, transactionBlockers: blockers.texts)
        return Result(inspection: inspection, warnings: warnings)
    }
}
