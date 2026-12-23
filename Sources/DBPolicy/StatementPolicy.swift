import DBCore
import DBLanguage

/// Decides what a text does before it runs (RO-1, RO-2, RO-5, RO-6, QRY-5, APR-4).
///
/// It fails closed: whatever it does not recognize is `unknown`, and a statement is allowed in read-only only when every part
/// of it is known. Functions are the exception: an unknown one is allowed with a warning that names it.
///
/// It judges the text alone. A view, an operator, a foreign table or a user function can still hide an effect, so the server's
/// own read-only transaction is always needed too (D5).
public enum StatementPolicy {
    /// Longer texts are not analyzed.
    static let maximumLength = 16 * 1024 * 1024

    public static func assess(_ text: String, engine: Engine) -> StatementAssessment {
        guard text.utf8.count <= maximumLength else {
            var findings = Findings()
            findings.refuse("The text is too long to check.", kind: .unknown)
            return findings.assessment(statementCount: 1)
        }
        let result = switch engine {
        case .postgres: SQLPolicy.assess(text, dialect: .postgres)
        case .mysql: SQLPolicy.assess(text, dialect: .mysql)
        case .redis: RedisPolicy.assess(text)
        case .memcached: MemcachedPolicy.assess(text)
        case .mongodb: MongoPolicy.assess(text)
        case .sqlite: SQLPolicy.assess(text, dialect: .sqlite)
        case .bigquery: SQLPolicy.assess(text, dialect: .bigquery)
        }
        var findings = result.findings
        if result.count == 0, findings.violations.isEmpty { findings.refuse("There is no statement to run.", kind: .unknown) }
        if result.count > 1 {
            findings.refuse("Read-only mode runs one statement at a time.")
            findings.warn(.caution, "Contains \(result.count) statements.")
        }
        return findings.assessment(statementCount: result.count)
    }
}
