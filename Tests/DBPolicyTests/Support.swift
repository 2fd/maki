import DBCore
import DBPolicy
import Testing

func assess(_ text: String, _ engine: Engine) -> StatementAssessment { StatementPolicy.assess(text, engine: engine) }

/// The statement runs in read-only, and nothing about it needs a warning unless the test says so.
func expectAllowed(_ text: String, _ engine: Engine, warns: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) {
    let result = assess(text, engine)
    #expect(result.isAllowedReadOnly, "\(result.readOnlyViolations)", sourceLocation: sourceLocation)
    #expect(result.kind == .read, sourceLocation: sourceLocation)
    #expect(result.statementCount == 1, sourceLocation: sourceLocation)
    #expect(!result.isDestructive, sourceLocation: sourceLocation)
    if !warns { #expect(result.warnings.filter { $0.severity != .info } == [], sourceLocation: sourceLocation) }
}

/// Refused, and for the expected reason: a refusal for another reason would hide that the attack itself is not detected.
func expectRefused(_ text: String, _ engine: Engine, because reason: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let result = assess(text, engine)
    #expect(!result.isAllowedReadOnly, sourceLocation: sourceLocation)
    #expect(result.readOnlyViolations.contains { $0.localizedStandardContains(reason) }, "\(result.readOnlyViolations)", sourceLocation: sourceLocation)
}

/// A statement and part of the reason to refuse it.
struct Refusal: Sendable, CustomTestStringConvertible {
    let text: String
    let reason: String
    init(_ text: String, _ reason: String) { self.text = text; self.reason = reason }
    var testDescription: String { String(text.prefix(120)) }
}
