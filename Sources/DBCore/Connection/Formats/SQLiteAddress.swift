import Foundation

/// The path of a SQLite file, in every way that people write it (LITE-1). It is only text here: whether the file exists, and what it is, is
/// for the driver to say.
enum SQLiteAddress {
    private static let prefixes = ["jdbc:sqlite:", "sqlite3:", "sqlite:", "file:"].map { Array($0.unicodeScalars) }
    private static let endings: Set = ["db", "sqlite", "sqlite3", "db3", "s3db", "sl3", "sdb", "sqlitedb", "sqlite-db"]
    /// Files next to the one of the database, which SQLite makes and deletes.
    private static let companions = ["-wal", "-shm", "-journal"]
    /// Folders at the start of a real path of a Mac. `/api/users` is not one.
    private static let roots: Set = ["Users", "Volumes", "private", "var", "tmp", "Library", "opt"]
    private static let otherEndings: [String: String] = [
        "json": "Drop the file, or paste what it has inside.", "jsonc": "Drop the file, or paste what it has inside.", "toml": "Drop the file, or paste what it has inside.",
        "env": "Paste what it has inside.", "yml": "Paste what it has inside.", "yaml": "Paste what it has inside.",
        "sql": "It is a script. Open a connection first, and restore it there.", "dump": "Open a connection first, and restore it there.",
        "pem": "It is a certificate. Choose it in the TLS settings of a connection.", "p12": "It is a certificate. Choose it in the TLS settings of a connection.",
    ]

    // MARK: Finding it

    /// The first line that is a file, as a whole.
    static func locate(in text: PastedText, as kind: ServiceKind?) -> (line: Int, text: Scalars)? {
        for (number, line) in text.lines.enumerated() {
            if isDataSource(line) { return (number, line) }
            let isAssigned = line.first != "/" && line.first != "~"
            var value = ConnectionStringLocator.unwrap(line)
            // The rest of the line of a `.env` file, after a value without quotes.
            if isAssigned, value.count != line.count, line.last != "\"", line.last != "'" { value = PastedVariables.droppingComment(value) }
            if prefix(of: value) != nil || isDataSource(value) || isPath(value, isChosen: kind == .sqlite) { return (number, value) }
        }
        return nil
    }

    /// For addresses in the middle of other text.
    static func hasUsualName(_ text: Scalars) -> Bool {
        let path = text.prefix { $0 != "?" && $0 != "#" }
        return endings.contains(ending(of: String(path)))
    }

    private static func prefix(of text: Scalars) -> [Unicode.Scalar]? {
        if text.starts(with: "sqlite+".unicodeScalars), let colon = text.prefix(40).firstIndex(of: ":") {
            // SQLAlchemy names the library, and one of them is not for files.
            return String(text[..<colon]) == "sqlite+libsql" ? nil : Array(text[...colon])
        }
        return prefixes.first { prefix in text.count >= prefix.count && String(text.prefix(prefix.count)).lowercased() == String(String.UnicodeScalarView(prefix)) }
    }

    private static func isPath(_ text: Scalars, isChosen: Bool) -> Bool {
        guard text.count > 1, text.count <= 4096, text.first == "/" || text.starts(with: "~/".unicodeScalars), text.last != "/" else { return false }
        let path = String(text), ending = ending(of: path)
        if isChosen || endings.contains(ending) || companions.contains(where: path.hasSuffix) { return true }
        let first = path.split(separator: "/").first.map(String.init) ?? ""
        return path.split(separator: "/").count > 1 && (first == "~" || roots.contains(first))
    }

    private static func ending(of path: String) -> String {
        let name = path.split(separator: "/").last ?? ""
        return name.lastIndex(of: ".").map { name[name.index(after: $0)...].lowercased() } ?? ""
    }

    // MARK: Reading it

    static func parse(_ text: Scalars) throws -> ParsedConnection {
        if isDataSource(text) { return try parseDataSource(text) }
        guard let prefix = prefix(of: text) else {
            // Terminal escapes the spaces of a path that is dropped on it.
            return try connection(to: String(text).replacing(/\\(.)/) { $0.output.1 })
        }
        if String(String.UnicodeScalarView(prefix)).contains("cipher") { throw encrypted }
        let isJDBC = prefix.first == "j", name = String(String.UnicodeScalarView(prefix)), rest = text.dropFirst(prefix.count)
        if isJDBC, let inner = Self.prefix(of: rest) , String(String.UnicodeScalarView(inner)) == "file:" { return try parse(rest) }

        var path = rest.prefix { $0 != "?" && (isJDBC || $0 != "#") }
        let tail = rest.dropFirst(path.count)
        let query: Scalars = tail.first == "?" ? tail.dropFirst().prefix { isJDBC || $0 != "#" } : []
        let slashes = path.prefix { $0 == "/" }.count
        var notes: [String] = []
        if name == "file:" {
            // `file:///path` and `file://localhost/path`. Any other name there is another computer.
            if slashes >= 2 {
                let authority = path.dropFirst(2).prefix { $0 != "/" }
                guard authority.isEmpty || String(authority).lowercased() == "localhost" else {
                    throw DBError.unsupported("The file is on another computer. Mount its disk, and choose the file there.")
                }
                path = path.dropFirst(2 + authority.count)
            }
        } else if slashes >= 4 {
            path = path.dropFirst(3)
        } else if slashes == 3, !isJDBC {
            // SQLAlchemy reads what follows as relative, and sqlx as absolute.
            let first = path.dropFirst(3).prefix { $0 != "/" }
            if roots.contains(String(first)) {
                path = path.dropFirst(2)
                notes.append("Some tools read “sqlite:///” as a path inside of the project. Check that the file is the right one.")
            } else {
                path = path.dropFirst(3)
            }
        } else if slashes == 2, !isJDBC {
            path = path.dropFirst(2)
        }
        return try connection(to: isJDBC ? String(path) : PercentEncoding.decode(path).text, parameters: ConnectionParameters(query: query), notes: notes)
    }

    /// `sqlite3 -readonly shop.db "select 1"`
    static func parse(command: ShellCommand, _ tool: ToolCommand.Tool) throws -> ParsedConnection? {
        var path: String?, parameters = ConnectionParameters([])
        for (meaning, value) in ToolCommand.read(command.words, tool) {
            switch meaning {
            case .address: path = value
            case .flag(let name, let value): parameters.complete(name, value)
            default: break
            }
        }
        guard let path else { return nil }
        return path.hasPrefix("file:") ? try parse(path.scalars) : try connection(to: path, parameters: parameters)
    }

    /// - Parameter path: absolute, relative or starting with `~/`.
    static func connection(to path: String, parameters: ConnectionParameters = ConnectionParameters([]), notes: [String] = []) throws -> ParsedConnection {
        var path = FilePath.expandingHome(path), parameters = parameters, notes = notes
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        let mode = parameters.take("mode")?.lowercased() ?? ""
        guard !name.isEmpty, name != ":memory:", !path.hasPrefix(":"), mode != "memory" else {
            throw DBError.unsupported("A database in memory has no file to open. Choose a database file.")
        }
        if let explanation = otherEndings[ending(of: path)] { throw DBError.unsupported("This is not a file of SQLite. \(explanation)") }
        if let companion = companions.first(where: path.hasSuffix) {
            path.removeLast(companion.count)
            notes.append("The file is a companion that SQLite makes. It is set to the database next to it.")
        }
        var file = SQLiteFile(path: path)
        file.isReadOnly = mode == "ro"
        file.isImmutable = parameters.takeFlag("immutable") ?? false
        if file.isImmutable { notes.append("“immutable” reads the file without locks. If another app writes to it, the results can be wrong. Turn it off unless you are sure.") }
        if mode == "rwc" { notes.append("The file is never created. It has to exist.") }
        if parameters.contains("key", "hexkey", "password") { throw encrypted }
        if !parameters.remaining.isEmpty { notes.append("Only “mode=ro” and “immutable” are used. The other parameters were ignored.") }

        var draft = ServiceDraft(.file(file))
        if !FilePath.isWhole(path) {
            draft.missing.insert(.file)
            notes.append("The path is relative to a folder that only the project knows. Choose the file.")
        }
        (draft.notes, draft.isLocal) = (notes, true)
        draft.name = name.hasPrefix(".") ? name : String(file.name.split(separator: ".").first ?? Substring(file.name))
        return try draft.finish()
    }

    private static let encrypted = DBError.unsupported("The file is encrypted with a password, which is not supported. Decrypt a copy with the app that made it.")

    // MARK: .NET

    /// `Data Source=/path/app.db;Mode=ReadOnly`. SQL Server also has a data source, which is a server.
    private static func isDataSource(_ text: Scalars) -> Bool {
        guard text.contains("="), text.count <= 8192 else { return false }
        guard let source = dataSource(SemicolonSettings.parse(text)) else { return false }
        return source == ":memory:" || source.hasPrefix("file:") || source.contains("/") || endings.contains(ending(of: source))
    }

    private static func dataSource(_ settings: [String: String]) -> String? {
        guard settings["initialcatalog"] == nil, settings["server"] == nil, settings["driver"] == nil else { return nil }
        return settings["datasource"] ?? settings["filename"]
    }

    private static func parseDataSource(_ text: Scalars) throws -> ParsedConnection {
        let settings = SemicolonSettings.parse(text)
        guard settings["password"] == nil else { throw encrypted }
        let source = dataSource(settings) ?? "", mode = settings["mode"]?.lowercased() ?? ""
        if source.hasPrefix("file:") { return try parse(source.scalars) }
        return try connection(to: source, parameters: ConnectionParameters([(key: "mode", value: ["readonly": "ro", "memory": "memory"][mode] ?? "")]))
    }
}
