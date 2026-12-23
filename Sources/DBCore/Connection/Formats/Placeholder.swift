import Foundation

/// What the panels of the services write where the user has to type something (SVC-3): `<db_password>`, `[YOUR-PASSWORD]`, `${DB_PASSWORD}`,
/// `********`. A connection never takes it for the real value.
enum Placeholder {
    private static let words: Set = [
        "password", "passwd", "pass", "pwd", "secret", "token", "user", "username", "name", "host", "hostname", "server", "endpoint", "cluster", "address",
        "port", "database", "db", "dbname", "your", "my", "project", "ref", "account", "id", "region", "instance", "key", "tenant", "org", "organization",
    ]

    /// A whole user, password or name in a URI, before it is decoded. There, `<` can only be written without an escape by who left it to fill in.
    static func isWhole(_ text: Scalars) -> Bool {
        guard let first = text.first, let last = text.last, text.count > 2 else { return false }
        if first == "<", last == ">" { return isPlain(text.dropFirst().dropLast()) }
        return isValue(text)
    }

    /// A value that may be real, such as the one of an option: only known words in brackets count.
    static func isValue(_ text: Scalars) -> Bool {
        guard let first = text.first, let last = text.last, text.count > 2 else { return false }
        if text.allSatisfy({ $0 == "*" }) || text.allSatisfy({ $0 == "•" }) { return true }
        if (first == "<" && last == ">") || (first == "[" && last == "]") { return hasKnownWord(text.dropFirst().dropLast()) }
        if first == "{", last == "}" { return hasKnownWord(text.filter { $0 != "{" && $0 != "}" }[...]) }
        return isReference(text)
    }

    static func isValue(_ text: String) -> Bool { isValue(text.scalars) }

    /// `$(command)`, `` `command` ``, `${NAME}` or `$NAME`: what only a shell knows.
    static func isReference(_ text: Scalars) -> Bool {
        if isSubstitution(text) { return true }
        guard text.first == "$", text.count > 3 else { return false }
        let name = text.dropFirst()
        if name.first == "{" { return name.last == "}" }
        return name.allSatisfy { ("A"..."Z").contains($0) || $0.isASCIIDigit || $0 == "_" } && name.first?.isASCIIDigit == false
    }

    static func isSubstitution(_ text: Scalars) -> Bool { text.starts(with: "$(".unicodeScalars) || (text.first == "`" && text.last == "`" && text.count > 2) }

    /// Part of a name: `db.[PROJECT-REF].supabase.co`, `<cluster>.mongodb.net`, `postgres.[YOUR-TENANT-ID]`.
    static func isInside(_ text: Scalars) -> Bool {
        if isReference(text) { return true }
        for (open, close) in [("<", ">"), ("[", "]"), ("{", "}")] as [(Unicode.Scalar, Unicode.Scalar)] {
            guard let start = text.firstIndex(of: open), let end = text[start...].firstIndex(of: close) else { continue }
            let content = text[(start + 1)..<end]
            if open == "<" ? isPlain(content) : hasKnownWord(content.drop { $0 == "{" }) { return true }
        }
        return false
    }

    private static func isPlain(_ text: Scalars) -> Bool {
        (1...80).contains(text.count) && text.allSatisfy { $0.isASCIIAlphanumeric || $0.isBlank || "_-.'".unicodeScalars.contains($0) }
    }

    private static func hasKnownWord(_ text: Scalars) -> Bool {
        guard isPlain(text) else { return false }
        return text.split { !$0.isASCIILetter }.contains { words.contains(String($0).lowercased()) }
    }
}
