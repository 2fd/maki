import Foundation

/// What a statement does, as decided by `DBPolicy`. Anything not understood is `unknown`, which is never read-only.
public enum StatementKind: String, Sendable, Hashable, Codable {
    case read, write, schemaChange, administration, unknown
}

public struct StatementWarning: Sendable, Hashable, Codable {
    public enum Severity: String, Sendable, Hashable, Codable { case info, caution, danger }
    public var severity: Severity
    public var message: String
    public init(severity: Severity, message: String) { self.severity = severity; self.message = message }
}

public struct StatementAssessment: Sendable, Hashable {
    /// The most privileged kind among all statements.
    public var kind: StatementKind
    public var statementCount: Int
    /// Reasons why a read-only connection must refuse it. Empty means allowed (RO-1…RO-6).
    public var readOnlyViolations: [String]
    /// `DROP`, `TRUNCATE`, `DELETE`/`UPDATE` without `WHERE`, `FLUSHALL`, … (QRY-5, APR-4).
    public var isDestructive: Bool
    public var warnings: [StatementWarning]
    /// `DBError.syntax`, when the parser of this app rejects the text: it can never run, whatever the access. Show this instead of
    /// a refusal, and never ask the user to approve it. SQL is only parsed by the server, so it never sets this.
    public var syntaxError: DBError?

    public var isAllowedReadOnly: Bool { readOnlyViolations.isEmpty && kind == .read }

    public init(kind: StatementKind, statementCount: Int, readOnlyViolations: [String] = [], isDestructive: Bool = false,
                warnings: [StatementWarning] = [], syntaxError: DBError? = nil) {
        self.kind = kind
        self.statementCount = statementCount
        self.readOnlyViolations = readOnlyViolations
        self.isDestructive = isDestructive
        self.warnings = warnings
        self.syntaxError = syntaxError
    }
}
