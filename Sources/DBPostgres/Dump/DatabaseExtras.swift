/// What belongs to a database and not to something inside it. Only a restore that creates the database would bring it back (DMP-4).
struct DatabaseExtras: Sendable {
    /// Only the names, because the value of one can be a secret.
    var settings: [String] = []
    var hasComment = false, hasPrivileges = false

    /// `nil` if there is nothing.
    var warning: String? {
        var parts = settings.isEmpty ? [] : ["its settings (\(settings.map { $0.forDisplay(limit: 64) }.joined(separator: ", ")))"]
        if hasComment { parts.append("its comment") }
        if hasPrivileges { parts.append("its privileges") }
        return parts.isEmpty ? nil : "What belongs to the database itself is not restored with its tables: \(parts.listed())."
    }
}
