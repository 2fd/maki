import DBCore
import DBLanguage

/// What the analysis of one or more statements found. `refuse` is the only way to raise the kind, so nothing can be classified
/// as more than a read without a reason to show.
struct Findings {
    private static let maximumMessages = 20
    private static let maximumNames = 5

    private(set) var kind = StatementKind.read
    private(set) var violations: [String] = []
    private(set) var warnings: [StatementWarning] = []
    private(set) var isDestructive = false
    private(set) var syntaxError: DBError?
    /// Only grows, like `kind`.
    private(set) var action = AgentAction.read
    private var unknownFunctions: [String] = []
    private var attributes: [String] = []

    /// - Parameter action: what an agent needs to run it. Only `.update` when nothing is deleted for sure. `nil` is `.delete`, except for what is refused
    ///   without having an effect.
    mutating func refuse(_ reason: String, kind: StatementKind = .read, action: AgentAction? = nil) {
        if kind.privilege > self.kind.privilege { self.kind = kind }
        self.action = max(self.action, action ?? (kind == .read ? .update : .delete))
        guard violations.count < Self.maximumMessages, !violations.contains(reason) else { return }
        violations.append(reason)
    }

    mutating func warn(_ severity: StatementWarning.Severity, _ message: String) {
        let warning = StatementWarning(severity: severity, message: message)
        guard warnings.count < Self.maximumMessages, !warnings.contains(warning) else { return }
        warnings.append(warning)
    }

    /// Refuses a statement that has an effect, and warns with the same words where it is allowed to run.
    mutating func refuseEffect(_ message: String, kind: StatementKind, action: AgentAction? = nil, isDestructive: Bool = false) {
        refuse(message, kind: kind, action: isDestructive ? .delete : action)
        warn(isDestructive ? .danger : .caution, message)
        if isDestructive { self.isDestructive = true }
    }

    /// Refuses a text that the parser of this app rejects, and keeps the place of the mistake.
    mutating func refuseUnreadable(_ error: any Error) {
        guard case DBError.syntax(let message, _) = error else { return refuse("The command could not be read.", kind: .unknown) }
        syntaxError = error as? DBError
        refuse("The command could not be read. \(message)", kind: .unknown)
    }

    /// A session that only reads stops the ones of a read. In any other one, they can delete.
    var hidesEffects: Bool { !unknownFunctions.isEmpty || !attributes.isEmpty }

    mutating func noteUnknownFunction(_ name: String) { Self.note(name, in: &unknownFunctions) }

    /// `(value).name`, where nothing in the text says whether it is a field or a call.
    mutating func noteAttribute(_ name: String) { Self.note(name, in: &attributes) }

    private static func note(_ name: String, in names: inout [String]) {
        guard names.count <= maximumNames, !names.contains(name) else { return }
        names.append(name)
    }

    private static func list(_ names: [String], _ form: (String) -> String) -> String {
        names.prefix(maximumNames).map { form(printable($0)) }.joined(separator: ", ") + (names.count > maximumNames ? " and more" : "")
    }

    mutating func merge(_ other: Findings) {
        if other.kind.privilege > kind.privilege { kind = other.kind }
        action = max(action, other.action)
        isDestructive = isDestructive || other.isDestructive
        syntaxError = syntaxError ?? other.syntaxError
        for reason in other.violations { refuse(reason) }
        // A long batch must not push the worst warning out of the list.
        for warning in other.warnings where warning.severity == .danger && warnings.count >= Self.maximumMessages && !warnings.contains(warning) {
            guard let index = warnings.lastIndex(where: { $0.severity != .danger }) else { break }
            warnings.remove(at: index)
            warnings.append(warning)
        }
        for warning in other.warnings { warn(warning.severity, warning.message) }
        for name in other.unknownFunctions { noteUnknownFunction(name) }
        for name in other.attributes { noteAttribute(name) }
    }

    func assessment(statementCount: Int) -> StatementAssessment {
        var warnings = warnings
        if !unknownFunctions.isEmpty {
            warnings.append(.init(severity: .caution, message: "Calls functions with unknown effects: \(Self.list(unknownFunctions) { "\($0)()" })."))
        }
        if !attributes.isEmpty {
            warnings.append(.init(severity: .info, message: "Reads fields, or calls functions with these names: \(Self.list(attributes) { ".\($0)" })."))
        }
        let order: [StatementWarning.Severity] = [.danger, .caution, .info]
        let sorted = order.flatMap { severity in warnings.filter { $0.severity == severity } }
        return StatementAssessment(kind: kind, statementCount: statementCount, readOnlyViolations: violations,
                                   isDestructive: isDestructive, warnings: sorted, action: action != .read && hidesEffects ? .delete : action, syntaxError: syntaxError)
    }
}

private extension StatementKind {
    var privilege: Int {
        switch self {
        case .read: 0
        case .write: 1
        case .schemaChange: 2
        case .administration: 3
        case .unknown: 4
        }
    }
}

/// A name from the statement, safe to show inside a message: short, and with invisible or directional characters escaped.
func printable(_ name: String) -> String {
    var result = ""
    for (index, scalar) in name.unicodeScalars.enumerated() {
        if index == 60 { return result + "…" }
        let properties = scalar.properties
        if (scalar.isASCII && scalar.value >= 0x20 && scalar.value != 0x7F) || (!scalar.isASCII && properties.isAlphabetic && !properties.isDefaultIgnorableCodePoint) {
            result.unicodeScalars.append(scalar)
        } else {
            result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
        }
    }
    return result
}

/// Words of a multi-line literal.
func words(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }
