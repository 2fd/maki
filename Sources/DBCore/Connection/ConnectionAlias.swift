import Foundation

/// The name agents use for a connection: lowercase letters, digits, `-` and `_`.
public enum ConnectionAlias {
    public static let maximumLength = 64

    /// Always returns a valid alias.
    public static func slugify(_ text: String) -> String {
        let plain = text.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? text
        var slug = ""
        for scalar in plain.lowercased().unicodeScalars {
            if isAllowed(scalar) { slug.unicodeScalars.append(scalar) } else if !slug.isEmpty, slug.last != "-" { slug.append("-") }
        }
        let trimmed = cut(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-_")), to: maximumLength)
        return trimmed.isEmpty ? "connection" : trimmed
    }

    /// Adds `-2`, `-3`, … when another connection has the alias.
    public static func unique(_ alias: String, among existing: some Sequence<String>) -> String {
        let taken = Set(existing)
        guard taken.contains(alias) else { return alias }
        var number = 2
        while true {
            let suffix = "-\(number)"
            let candidate = cut(alias, to: maximumLength - suffix.count) + suffix
            if !taken.contains(candidate) { return candidate }
            number += 1
        }
    }

    /// What is wrong with an alias typed by the user, or `nil` when it can be saved.
    /// `existing` are the aliases of the other connections.
    public static func problem(with alias: String, among existing: some Sequence<String> = EmptyCollection<String>()) -> String? {
        guard let first = alias.unicodeScalars.first else { return "Type an alias." }
        guard alias.unicodeScalars.allSatisfy(isAllowed) else { return "Use only lowercase letters, digits, “-” and “_”." }
        // A leading dash would read as an option of the CLI.
        guard first.isASCIIAlphanumeric else { return "Start with a letter or a digit." }
        guard alias.count <= maximumLength else { return "Use at most \(maximumLength) characters." }
        return existing.contains(alias) ? "Another connection already uses this alias." : nil
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || scalar.isASCIIDigit || scalar == "-" || scalar == "_"
    }

    private static func cut(_ text: String, to length: Int) -> String {
        var result = text.prefix(length)
        while result.last == "-" || result.last == "_" { result.removeLast() }
        return String(result)
    }
}
