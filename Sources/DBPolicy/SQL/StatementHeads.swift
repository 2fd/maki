import DBCore

/// What the statements that are neither queries nor row changes do, by their first word.
struct StatementHeads {
    var message: String
    var kind: StatementKind
    /// `.update` only for what deletes nothing for sure. `refine` looks at the rest of the statement.
    var action = AgentAction.delete
    var isDestructive = false

    /// `nil` when the word starts no known statement.
    static func effect(of head: String, dialect: SQLDialect) -> StatementHeads? {
        let own = switch dialect {
        case .postgres, .mysql: StatementHeads?.none
        case .sqlite: sqlite(head)
        case .bigquery: bigQuery(head)
        }
        if let own { return own }
        switch head {
        case "CREATE": return .init(message: "Creates database objects.", kind: .schemaChange, action: .update)
        case "ALTER": return .init(message: "Changes database objects.", kind: .schemaChange, action: .update)
        case "RENAME": return .init(message: "Renames database objects.", kind: .schemaChange, action: .update)
        case "COMMENT" where dialect.has(.comments): return .init(message: "Changes the comment of an object.", kind: .schemaChange, action: .update)
        case "DROP": return .init(message: "Drops database objects and their data.", kind: .schemaChange, isDestructive: true)
        case "TRUNCATE": return .init(message: "Deletes every row with TRUNCATE.", kind: .write, isDestructive: true)
        case "COPY", "LOAD", "IMPORT", "UNLOAD": return .init(message: "\(head) moves data between tables and files.", kind: .write)
        case "REFRESH": return .init(message: "Rebuilds a materialized view.", kind: .write, action: .update)
        case "CALL", "DO", "EXECUTE", "PREPARE": return .init(message: "\(head) runs code that cannot be checked.", kind: .unknown)
        case "SHUTDOWN", "RESTART": return .init(message: "Stops the server.", kind: .administration, isDestructive: true)
        case "PURGE": return .init(message: "Deletes server logs.", kind: .administration, isDestructive: true)
        case "GRANT", "REVOKE": return .init(message: "Changes permissions.", kind: .administration)
        case "BEGIN", "START", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "END", "ABORT", "XA":
            return .init(message: "\(head) controls a transaction or a service.", kind: .administration)
        case "VACUUM", "ANALYZE", "ANALYSE", "REINDEX", "OPTIMIZE", "CLUSTER":
            return .init(message: "\(head) does maintenance and doesn’t change the data.", kind: .administration, action: .update)
        default:
            return administrationHeads.contains(head) ? .init(message: "\(head) changes the server or the session.", kind: .administration) : nil
        }
    }

    private static let administrationHeads = words("""
        BACKUP BINLOG CACHE CANCEL CHANGE CHECK CHECKPOINT CHECKSUM CLONE CLOSE DEALLOCATE DECLARE DISCARD FETCH FLUSH
        HANDLER INSTALL KILL LISTEN LOCK MOVE NOTIFY PAUSE REASSIGN REPAIR RESET RESTORE RESUME SECURITY SET STOP UNINSTALL
        UNLISTEN UNLOCK USE
        """)

    /// Looks past the first word. `words` is the whole statement in uppercase, with nil where there is no word.
    mutating func refine(head: String, words: [String?], dialect: SQLDialect) {
        let next = words.dropFirst().first ?? nil
        let object = words.dropFirst().compactMap { $0 }.first { !["OR", "REPLACE", "IF", "NOT", "EXISTS"].contains($0) }
        if head == "CREATE" || head == "ALTER", !Self.deletesNothing(head, words) { action = .delete }
        switch head {
        case "CREATE", "ALTER", "DROP":
            if ["USER", "ROLE", "GROUP", "SYSTEM"].contains(object ?? "") {
                message = object == "SYSTEM" ? "Changes the server configuration." : "\(head) \(object ?? "") changes who can access the server."
                kind = .administration
            } else if head == "ALTER", Self.dropsData(words) {
                message = "Drops columns or partitions and their data."
                isDestructive = true
            } else if head == "CREATE", object == "TABLE", next == "OR" {
                message = "Creates a table, and drops the existing one with its data."
                isDestructive = true
            }
        // PostgreSQL. A plain one lets others go on.
        case "VACUUM" where dialect == .postgres && words.contains("FULL"), "CLUSTER" where dialect == .postgres:
            message = "\(head)\(head == "VACUUM" ? " FULL" : "") writes the table again, and nobody can use it until it ends."
        case "COPY" where words.contains("PROGRAM"):
            message = "COPY … PROGRAM runs a program on the server."
            kind = .administration
        case "LOAD" where next != "DATA" && next != "XML":
            message = "LOAD changes the server or the session."
            kind = .administration
        case "RESET" where dialect.has(.binaryLogs) && (next == "MASTER" || next == "BINARY"):
            message = "Deletes the binary logs."
            isDestructive = true
        case "REASSIGN": message = "Changes the owner of database objects."
        default: break
        }
    }

    /// What can be created without deleting anything, now or later: a trigger, a rule or a function can delete when somebody else updates.
    private static let plainObjects = words("TABLE INDEX VIEW SEQUENCE SCHEMA TYPE")
    private static let objectAttributes = words("""
        OR REPLACE IF NOT EXISTS TEMP TEMPORARY GLOBAL LOCAL UNLOGGED UNIQUE MATERIALIZED RECURSIVE FULLTEXT SPATIAL CLUSTERED NONCLUSTERED
        """)
    /// In an `ALTER`. Most of them work with whole partitions or files of a table in MySQL, where another engine can also keep no rows.
    private static let losses = words("TRUNCATE DISCARD EXCHANGE DETACH IMPORT REORGANIZE COALESCE REMOVE ENGINE USING")
    /// Another statement inside: `CREATE SCHEMA s CREATE TRIGGER …`, `CREATE TABLE t AS WITH d AS (DELETE …) SELECT …`.
    private static let innerStatements = words("CREATE EXECUTE DELETE UPDATE INSERT MERGE")

    /// Of a `CREATE` or an `ALTER`. It says no when in doubt.
    private static func deletesNothing(_ head: String, _ words: [String?]) -> Bool {
        guard let object = words.dropFirst().first(where: { !objectAttributes.contains($0 ?? "") }) ?? nil,
              plainObjects.contains(object) || (head == "CREATE" && object == "DATABASE") else { return false }
        return !words.indices.dropFirst().contains { index in
            guard let word = words[index] else { return false }
            // `ON DELETE CASCADE` and `ON UPDATE CURRENT_TIMESTAMP` are part of a column.
            if innerStatements.contains(word), words[index - 1] != "ON" { return true }
            // Rows that delete themselves by their date, in BigQuery, CockroachDB and TiDB. And the ones that others replace, in SQLite.
            if word.hasPrefix("TTL") || word.contains("EXPIRATION") || word == "CONFLICT" { return true }
            return head == "ALTER" && losses.contains(word)
        }
    }

    /// `ALTER TABLE t DROP c`, but not `ALTER COLUMN c DROP NOT NULL` or `DROP CONSTRAINT x`.
    private static func dropsData(_ words: [String?]) -> Bool {
        let harmless: Set<String> = ["NOT", "DEFAULT", "IDENTITY", "EXPRESSION", "CONSTRAINT", "PRIMARY", "FOREIGN", "INDEX", "KEY", "CHECK"]
        return words.indices.contains { index in
            let next = index + 1 < words.count ? words[index + 1] : nil
            return words[index] == "TRUNCATE" || (words[index] == "DROP" && !harmless.contains(next ?? ""))
        }
    }
}
