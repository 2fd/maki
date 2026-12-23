import DBLanguage

/// Second layer of the read-only rules (RO-6), below `DBPolicy`: no read-only session sends anything else.
enum ReadOnlyGuard {
    /// Server commands distinguish upper and lower case; these are the spellings they accept.
    private static let commands: Set<String> = [
        "find", "aggregate", "count", "distinct", "listCollections", "listIndexes", "listDatabases", "explain", "hello", "isMaster", "ismaster",
        "ping", "buildInfo", "buildinfo", "collStats", "collstats", "dbStats", "dbstats",
    ]
    /// They tell who can use the server, and with more options also how they log in. Only the question of a dump is allowed, which has none.
    private static let accessCommands: Set<String> = ["usersInfo", "rolesInfo"]
    private static let explainable: Set<String> = ["find", "aggregate", "count", "distinct"]
    /// They write or run JavaScript, wherever they are.
    private static let forbiddenKeys: Set<String> = ["$out", "$merge", "$where", "$function", "$accumulator"]

    /// Why the command is not allowed, or `nil`.
    static func violation(in command: MongoDocument) -> String? {
        guard let first = command.first, commands.contains(first.key) || accessCommands.contains(first.key) && command.count == 1 && first.value == 1 else {
            return "\(command.first.map { "“\($0.key)”" } ?? "An empty command") is not allowed in a read-only connection."
        }
        if first.key == "explain" {
            guard let explained = first.value.documentValue?.first?.key, explainable.contains(explained) else {
                return "A read-only connection can only explain find, aggregate, count and distinct."
            }
        }
        var pending = [MongoValue.document(command)]
        while let value = pending.popLast() {
            switch value {
            case .document(let document), .javascriptWithScope(_, let document):
                if let key = document.first(where: { forbiddenKeys.contains($0.key) })?.key {
                    return "“\(key)” is not allowed in a read-only connection."
                }
                pending += document.map(\.value)
            case .array(let elements): pending += elements
            default: break
            }
        }
        return nil
    }
}
