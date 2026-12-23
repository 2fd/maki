import Foundation

/// The databases of a Worker in `wrangler.toml` or `wrangler.jsonc`, whole or in part (D1-1). Neither has a token.
struct WranglerFile {
    private struct Database: Hashable {
        var id: String?
        var name: String?
        /// Of the section of the file, such as `production`.
        var environment: String?
    }

    private var account: String?
    private var databases: [Database] = []

    static func read(_ text: PastedText) throws -> ParsedConnection? {
        // Everything else has to be cheap.
        guard text.text.contains("database_id") || text.text.contains("d1_databases") else { return nil }
        var file = WranglerFile()
        file.readJSON(text.text)
        if file.databases.isEmpty { file.readTOML(text.lines) }
        guard let first = file.databases.first else { return nil }
        let token = D1Address.token(in: text.variables)
        func connection(_ database: Database, _ alternatives: [ConnectionConfig] = []) throws -> ParsedConnection {
            try D1Address.connection(account: file.account, database: database.id, token: token, name: database.name, hints: [database.environment ?? ""],
                                     alternatives: alternatives)
        }
        var parsed = try connection(first, try file.databases.dropFirst().map { try connection($0).config })
        if file.databases.count > 1 { parsed.notes.insert("The file has \(file.databases.count) databases. The first one is used.", at: 0) }
        return parsed
    }

    private mutating func add(_ database: Database) {
        guard database.id != nil || database.name != nil, databases.count < 100,
              !databases.contains(where: { $0.id == database.id && $0.environment == database.environment }) else { return }
        databases.append(database)
    }

    // MARK: JSON

    private mutating func readJSON(_ text: String) {
        // Only the part of the databases: `"d1_databases": […]`.
        guard let root = PastedJSON.object(in: text).map({ $0["database_id"] == nil ? $0 : ["d1_databases": [$0]] }) ?? PastedJSON.object("{\(text)}") else { return }
        account = root["account_id"] as? String
        readSection(root, environment: nil)
        let sections = root["env"] as? [String: Any] ?? [:]
        for name in sections.keys.sorted() {
            guard let section = sections[name] as? [String: Any] else { continue }
            account = account ?? section["account_id"] as? String
            readSection(section, environment: name)
        }
    }

    private mutating func readSection(_ section: [String: Any], environment: String?) {
        for case let item as [String: Any] in section["d1_databases"] as? [Any] ?? [] {
            add(Database(id: item["database_id"] as? String, name: item["database_name"] as? String, environment: environment))
        }
    }

    // MARK: TOML

    /// Only what these files use: tables, lists of tables and strings.
    private mutating func readTOML(_ lines: [Scalars]) {
        var database: Database?, environment: String?, isDatabases = false
        for line in lines where line.first != "#" {
            if line.first == "[", let end = line.firstIndex(of: "]") {
                if let database { add(database) }
                let path = String(line[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: "[ ")).split(separator: ".").map(String.init)
                environment = path.first == "env" && path.count > 1 ? path[1] : nil
                isDatabases = path.last == "d1_databases"
                database = isDatabases ? Database(environment: environment) : nil
                continue
            }
            for (key, value) in Self.strings(in: line) {
                switch key {
                case "account_id": account = account ?? value
                case "database_id", "database_name":
                    // `d1_databases = [{ binding = "DB", database_id = "…" }]`, or lines without their title.
                    if database == nil || (!isDatabases && (key == "database_id" ? database?.id : database?.name) != nil) {
                        if let database { add(database) }
                        database = Database(environment: environment)
                    }
                    if key == "database_id" { database?.id = value } else { database?.name = value }
                default: break
                }
            }
        }
        if let database { add(database) }
    }

    /// Every `key = "value"` of a line.
    private static func strings(in line: Scalars) -> [(key: String, value: String)] {
        var result: [(String, String)] = []
        var index = line.startIndex
        while let equals = line[index...].firstIndex(where: { $0 == "=" || $0 == "#" }), line[equals] == "=" {
            let before = line[index..<equals].trimmingBlanks()
            let start = before.lastIndex { !$0.isASCIIAlphanumeric && $0 != "_" }.map { $0 + 1 } ?? before.startIndex
            let key = String(before[start...])
            let rest = line[(equals + 1)...].trimmingBlanks()
            guard let quote = rest.first, quote == "\"" || quote == "'", let end = rest.dropFirst().firstIndex(of: quote) else {
                index = equals + 1
                continue
            }
            result.append((key, String(rest[(rest.startIndex + 1)..<end])))
            index = end + 1
        }
        return result
    }
}
