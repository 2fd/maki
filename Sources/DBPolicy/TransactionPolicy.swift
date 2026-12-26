import DBCore
import DBLanguage

/// Whether what an agent asks for runs in a transaction (TX-1). The user sees it before approving.
public enum TransactionUse: String, Sendable, Hashable, Codable {
    /// Everything is saved at the end, or nothing is.
    case inside
    /// The agent asked for it with `--no-transaction`. Each statement is saved when it ends.
    case declined
    /// The service has none, and the statement does more than reading.
    case unavailable

    public var isInside: Bool { self == .inside }
}

extension ServiceKind {
    /// Several statements can be saved together, or not at all.
    public var hasTransactions: Bool {
        switch self {
        // D1 has no BEGIN from outside of a Worker, but it saves all the statements of one request or none.
        case .postgres, .mysql, .sqlite, .d1, .turso: true
        // BigQuery has them only inside of a script or a session, and this app opens none.
        case .bigquery, .redis, .memcached, .mongodb: false
        }
    }
}

/// What cannot run in a transaction, or ends the one where it is. Such a text is refused without asking the user, who would read that it is in a
/// transaction when it is not.
///
/// This judges the text alone. The drivers ask the server too, before they save anything.
public enum TransactionPolicy {
    /// They start or end a transaction. `ROLLBACK TO` only goes back to a savepoint, so it is allowed.
    private static let control = words("BEGIN START COMMIT END ABORT ROLLBACK XA")

    /// PostgreSQL refuses these in a transaction. The rest of the ones that it refuses are less usual, and it says so by itself.
    private static let postgresAlone = words("VACUUM")
    private static let postgresAloneObjects = words("DATABASE TABLESPACE SYSTEM")

    /// MySQL saves everything until then before it runs almost any other statement, and says nothing. So these are the only ones allowed.
    private static let mysqlInside = words("""
        SELECT WITH VALUES TABLE SHOW DESCRIBE DESC EXPLAIN INSERT REPLACE UPDATE DELETE LOAD DO SAVEPOINT RELEASE ROLLBACK
        """)

    /// SQLite refuses these in a transaction.
    private static let sqliteAlone = words("VACUUM ATTACH DETACH")

    /// Why the text cannot run in a transaction, as a sentence, or `nil`.
    public static func obstacle(in text: String, engine: Engine) -> String? {
        let dialect: SQLDialect
        switch engine {
        case .postgres: dialect = .postgres
        case .mysql: dialect = .mysql
        case .sqlite: dialect = .sqlite
        case .bigquery, .redis, .memcached, .mongodb: return "\(engine.displayName) has no transactions here."
        }
        for statement in StatementSplitter.split(text, language: .sql(dialect)) {
            let all = SQLLexer.tokenize(statement.text, dialect: dialect), tokens = all.filter { !$0.isTrivia }
            // Nobody knows what it has, so nobody can say that it ends no transaction.
            if all.contains(where: { $0.kind == .executableComment || $0.defect == .unterminated || $0.defect == .malformed }) {
                return "\(AppIdentity.appName) cannot read all of the text, and a part of it could end the transaction."
            }
            if let obstacle = obstacle(in: tokens, dialect: dialect, text: statement.text) { return obstacle }
        }
        return nil
    }

    private static func obstacle(in tokens: [SQLToken], dialect: SQLDialect, text: String) -> String? {
        let keywords = tokens.map(\.keyword)
        // A query between parentheses.
        guard let head = keywords.first ?? nil else { return nil }
        let isPartial = head == "ROLLBACK" && keywords.prefix(3).contains("TO")
        if control.contains(head), !isPartial { return "\(head) starts or ends a transaction by itself." }
        let alone = "\(head) cannot run in a transaction."
        switch dialect {
        case .postgres:
            if postgresAlone.contains(head) { return alone }
            let object = keywords.dropFirst().first ?? nil
            if head == "PREPARE", object == "TRANSACTION" { return "PREPARE TRANSACTION ends the transaction." }
            if ["CREATE", "DROP", "ALTER"].contains(head), let object, postgresAloneObjects.contains(object), (head == "ALTER") == (object == "SYSTEM") {
                return "\(head) \(object) cannot run in a transaction."
            }
            if ["CREATE", "DROP", "REINDEX"].contains(head), keywords.contains("CONCURRENTLY") { return "\(head) … CONCURRENTLY cannot run in a transaction." }
        case .mysql:
            if head == "SET", setsOnlyVariables(tokens) { return nil }
            // `CREATE TEMPORARY TABLE` saves nothing.
            if ["CREATE", "DROP"].contains(head), keywords.count > 2, keywords[1] == "TEMPORARY", keywords[2] == "TABLE" { return nil }
            if !mysqlInside.contains(head) || (head == "LOAD" && !["DATA", "XML"].contains(keywords.dropFirst().first ?? nil)) {
                return "MySQL can save the changes at once when it runs \(printable(head)), also in a transaction."
            }
        case .sqlite:
            if sqliteAlone.contains(head) { return alone }
            // Several of them do nothing in a transaction, and give no error.
            if head == "PRAGMA", !StatementPolicy.assess(text, engine: .sqlite).isAllowedReadOnly { return "A PRAGMA that changes something may do nothing in a transaction." }
        case .bigquery: break
        }
        return nil
    }

    /// `SET @a = 1`. `SET autocommit = 1` saves everything until then.
    private static func setsOnlyVariables(_ tokens: [SQLToken]) -> Bool {
        guard tokens.count > 1, tokens[1].kind == .variable, !tokens[1].text.hasPrefix("@@") else { return false }
        return !tokens.contains { $0.text.lowercased().contains("autocommit") }
    }
}
