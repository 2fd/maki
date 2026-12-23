import DBCore
import DBPolicy

/// What the safe mode of a connection says about a text that the user wants to run (QRY-5).
enum SafeModeGate: Equatable {
    case allowed
    /// Ask first, with the reasons.
    case needsConfirmation([String])
    case refused([String])

    static func decision(for assessment: StatementAssessment, mode: SafeMode) -> SafeModeGate {
        if mode == .readOnly, !assessment.isAllowedReadOnly {
            return .refused(["This connection is read-only."] + assessment.readOnlyViolations)
        }
        var reasons: [String] = []
        if mode == .confirmWrites, assessment.kind != .read { reasons.append("This connection asks before every write.") }
        if assessment.isDestructive {
            let dangers = assessment.warnings.filter { $0.severity == .danger }.map(\.message)
            reasons += dangers.isEmpty ? ["This deletes or changes data without a condition."] : dangers
        }
        return reasons.isEmpty ? .allowed : .needsConfirmation(reasons)
    }

    static func decision(for text: String, engine: Engine, mode: SafeMode) -> SafeModeGate {
        decision(for: StatementPolicy.assess(text, engine: engine), mode: mode)
    }
}

extension SafeMode {
    /// What the Read-only mode is worth in each engine. Redis, Memcached and MongoDB have nothing like a read-only session.
    static func readOnlyExplanation(for engine: Engine) -> String {
        let start = "The safe mode of this connection is Read-only."
        return switch engine {
        case .postgres, .mysql: "\(start) The server refuses changes too."
        case .redis, .mongodb: "\(start) The app blocks changes, but the server has no read-only mode. For more protection, log in with a user that can only read."
        case .memcached: "\(start) The app blocks changes, but the server has no read-only mode."
        }
    }
}
