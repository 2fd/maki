import DBCore
import DBLanguage
import Foundation

/// What a restore does with some statements of an SQL file, by their words.
extension SQLScriptStatement {
    /// Statements about owners are short, and a file can have others of hundreds of megabytes.
    private static let maximumRead = 64 << 10

    /// In uppercase.
    var verb: Substring { summary.prefix { $0 != " " } }

    /// It is about owners or privileges, which name roles that the target may not have (DMP-8).
    var isAboutOwnership: Bool {
        switch verb {
        case "GRANT", "REVOKE", "REASSIGN": return true
        case "ALTER":
            if summary.hasPrefix("ALTER DEFAULT PRIVILEGES") { return true }
            // `ALTER TABLE public.users OWNER TO ana`. With another action next to it, it goes to the server.
            let words = words
            guard let last = words.suffix(3).first, last.keyword == "OWNER", words.suffix(2).first?.keyword == "TO" else { return false }
            return !Self.isList(words)
        case "SET", "RESET":
            // `SET SESSION AUTHORIZATION ana`, `SET LOCAL ROLE ana`. In `SET role = ana` too.
            let names = words.prefix(3).dropFirst().compactMap(\.keyword)
            return ["ROLE", "SESSION_AUTHORIZATION"].contains(names.first) || names.dropFirst().first == "AUTHORIZATION"
                || (["SESSION", "LOCAL"].contains(names.first) && names.last == "ROLE")
        default: return false
        }
    }

    enum TransactionStep { case start, end, other }

    /// The part that a `BEGIN` or a `COMMIT` has in the transaction of the whole file. `nil` for the statements that are not about transactions.
    var transactionStep: TransactionStep? {
        switch verb {
        case "BEGIN", "START": .start
        case "COMMIT", "END":
            // `COMMIT PREPARED` and `COMMIT AND CHAIN` are something else.
            switch words.dropFirst().compactMap(\.keyword).filter({ $0 != "WORK" && $0 != "TRANSACTION" }) {
            case [], ["AND", "NO", "CHAIN"]: .end
            default: .other
            }
        default: nil
        }
    }

    /// How the file wants its strings from here on, if this statement says it. It must match what the reader of the file understands.
    var standardStrings: Bool? {
        switch verb {
        case "RESET", "DISCARD": return words.dropFirst().first.map { ["ALL", "STANDARD_CONFORMING_STRINGS"].contains($0.keyword) } == true ? true : nil
        case "SET":
            guard let setting = SettingName(assignedBy: String(decoding: bytes.prefix(200), as: UTF8.self)),
                  setting.name == "standard_conforming_strings" else { return nil }
            return !["off", "of", "false", "no", "0"].contains(setting.value)
        default: return nil
        }
    }

    /// The setting that a dump gives to a database: `ALTER DATABASE shop SET search_path TO …`, `ALTER ROLE ana IN DATABASE shop SET …`.
    var databaseSetting: String? {
        guard verb == "ALTER", let mark = words.firstIndex(where: { $0.keyword == "SET" }) else { return nil }
        return words.dropFirst(mark + 1).first?.name(in: .postgres)
    }

    /// `pg_restore` chooses these before the rows of a table too, by the schema that the archive says.
    var isSettingOfTool: Bool {
        guard verb == "SET", let setting = SettingName(assignedBy: String(decoding: bytes.prefix(200), as: UTF8.self)) else { return false }
        return ["search_path", "default_tablespace", "default_table_access_method", "default_with_oids"].contains(setting.name)
    }

    // MARK: Which table is each name

    /// `ALTER TABLE public.users RENAME TO old`, `ALTER TABLE app.users SET SCHEMA public`. After it, a name can be of another table.
    var movesNames: Bool {
        guard verb == "ALTER" else { return false }
        let tokens = SQLLexer.tokenize(String(decoding: bytes.prefix(Self.maximumRead), as: UTF8.self), dialect: .postgres).filter { !$0.isTrivia }, words = tokens.map(\.keyword)
        // Both go right after the name, before any text. If they are not in what this reads, a very long comment or name could hide them.
        guard bytes.count <= Self.maximumRead || words.count > 12 || tokens.last?.kind == .string else { return true }
        return zip(words, words.dropFirst()).contains { ($0 == "RENAME" && $1 == "TO") || ($0 == "SET" && $1 == "SCHEMA") }
    }

    /// Longer than the definition of any real table.
    private static let maximumTable = 4 << 20

    /// The rows of a table are also of another one. Each of them is its schema, if the statement says it, and its name.
    struct TableJoin {
        let child: [String], parent: [String]
    }

    /// `CREATE TABLE a PARTITION OF b`, `CREATE TABLE a () INHERITS (b)`, `ALTER TABLE b ATTACH PARTITION a`, `ALTER TABLE a INHERIT b`.
    /// - Returns: `nil` if nobody can read them.
    var tableJoins: [TableJoin]? {
        guard ["CREATE TABLE ", "CREATE FOREIGN TABLE ", "ALTER TABLE ", "ALTER FOREIGN TABLE "].contains(where: summary.hasPrefix) else { return [] }
        guard bytes.count <= Self.maximumTable else { return nil }
        let tokens = SQLLexer.tokenize(String(decoding: bytes, as: UTF8.self), dialect: .postgres).filter { !$0.isTrivia }
        var rest = tokens.drop { $0.keyword != "TABLE" }.dropFirst()
        func skip(_ words: String...) -> Bool {
            guard rest.prefix(words.count).map(\.keyword) == words else { return false }
            rest = rest.dropFirst(words.count)
            return true
        }
        func name() -> [String]? {
            guard let first = rest.popFirst()?.name(in: .postgres) else { return nil }
            guard rest.first?.isSymbol(".") == true else { return [first] }
            return rest.dropFirst().first?.name(in: .postgres).map { second in
                rest = rest.dropFirst(2)
                return [first, second]
            }
        }
        _ = skip("IF", "NOT", "EXISTS") || skip("IF", "EXISTS")
        _ = skip("ONLY")
        guard let table = name() else { return nil }
        var depth = 0, found: [TableJoin] = []
        guard verb == "CREATE" else {
            if rest.first?.isSymbol("*") == true { rest = rest.dropFirst() }
            // Any of its actions can be one of these. `pg_dump` writes only one in each statement.
            while !rest.isEmpty {
                if skip("ATTACH") {
                    guard skip("PARTITION"), let child = name() else { return nil }
                    found.append(TableJoin(child: child, parent: table))
                } else if skip("INHERIT") {
                    guard let parent = name() else { return nil }
                    found.append(TableJoin(child: table, parent: parent))
                }
                while let token = rest.popFirst(), depth != 0 || !token.isSymbol(",") { depth += token.isSymbol("(") ? 1 : token.isSymbol(")") ? -1 : 0 }
            }
            return found
        }
        if skip("PARTITION", "OF") { return name().map { [TableJoin(child: table, parent: $0)] } }
        while let token = rest.first {
            if depth == 0, skip("INHERITS") {
                repeat {
                    rest = rest.dropFirst()
                    guard let parent = name() else { return nil }
                    found.append(TableJoin(child: table, parent: parent))
                } while rest.first?.isSymbol(",") == true
                return found
            }
            depth += token.isSymbol("(") ? 1 : token.isSymbol(")") ? -1 : 0
            rest = rest.dropFirst()
        }
        return found
    }

    /// The schema of the names without one after this statement. `nil` if it could change it in a way that nobody can follow.
    /// - Parameter schema: Before it.
    func searchPath(after schema: [UInt8]?) -> [UInt8]? {
        if let chosen = SearchPath.schema(chosenBy: bytes) { return chosen }
        let keepsIt = switch verb {
        case "CREATE", "ALTER", "DROP", "COMMENT", "SECURITY", "REFRESH", "GRANT", "REVOKE": true
        case "SET": isSettingOfTool && SettingName(assignedBy: String(decoding: bytes.prefix(200), as: UTF8.self))?.name != "search_path"
        case "SELECT": createdLargeObject != nil || (bytes.starts(with: Data("SELECT pg_catalog.setval(".utf8)) && bytes.count { $0 == UInt8(ascii: "(") } == 1)
        default: false
        }
        return keepsIt ? schema : nil
    }

    // MARK: What replaces what exists

    private var createdLargeObject: String? { largeObject(between: "SELECT pg_catalog.lo_create('", and: "')").map { "LARGE OBJECT \($0)" } }

    /// What it creates, to compare it with what another one deletes. Everything with columns is also a relation.
    /// - Parameter schema: Of the names without one.
    func createdObjects(in schema: [UInt8]?) -> [String] {
        if let createdLargeObject { return [createdLargeObject] }
        guard verb == "CREATE", let object = object(in: schema) else { return [] }
        // `pg_dump` drops an aggregate by the types of its arguments, without their names.
        let types = objectKind == "AGGREGATE" ? Self.arguments(in: words)?.map { ($0.count > 1 ? $0.dropFirst() : $0[...]).joined(separator: " ") } : nil
        return [object] + (relation == nil ? [] : [Self.key("RELATION", objectName)]) + (types.map { [Self.key(objectKind, objectName, $0)] } ?? [])
    }

    /// The only thing that it deletes, in the ways that `pg_dump` has of doing it. `nil` for anything else.
    var deletedObject: String? {
        let words = words
        switch verb {
        case "SELECT":
            let number = largeObject(between: "SELECT pg_catalog.lo_unlink('", and: "')")
                ?? largeObject(between: "SELECT pg_catalog.lo_unlink(oid) FROM pg_catalog.pg_largeobject_metadata WHERE oid = '", and: "'")
            return number.map { "LARGE OBJECT \($0)" }
        case "CREATE":
            // An empty view takes the place of one that others need, until they are gone.
            return objectKind == "VIEW" && words.dropFirst().first?.keyword == "OR" ? object(in: nil) : nil
        case "DROP", "ALTER":
            guard let last = words.last, last.keyword != "CASCADE", !Self.isList(words) else { return nil }
            if verb == "DROP" { return object(in: nil) }
            // `ALTER TABLE ONLY public.users DROP CONSTRAINT users_pkey`, `… ALTER COLUMN id DROP DEFAULT`
            guard let mark = words.firstIndex(where: { $0.keyword == "DROP" }), ["CONSTRAINT", "DEFAULT"].contains(words.dropFirst(mark + 1).first?.keyword) else { return nil }
            return objectKind == "TABLE" ? Self.key("RELATION", objectName) : object(in: nil)
        default: return nil
        }
    }

    /// Kind, name, and what else says which one it is. `nil` if this app cannot tell.
    private func object(in schema: [UInt8]?) -> String? {
        let words = words
        switch objectKind {
        case "TRIGGER", "POLICY", "RULE": return objectOwner.isEmpty ? nil : Self.key(objectKind, objectName, objectOwner)
        case "INDEX":
            // `CREATE INDEX` only says the schema of the table, and `DROP INDEX` the one of the index. Both are the same.
            let owner = verb == "CREATE" ? objectOwner : objectName
            guard let name = objectName.last, let place = owner.count > 1 ? owner[0] : schema.map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
            return Self.key(objectKind, [place, name])
        case "FUNCTION", "PROCEDURE", "AGGREGATE": return Self.arguments(in: words).map { Self.key(objectKind, objectName, $0.map { $0.joined(separator: " ") }) }
        case "CAST": return Self.arguments(in: words).map { Self.key(objectKind, $0.flatMap(\.self)) }
        case "OPERATOR", "USER MAPPING", "TRANSFORM":
            // `OPERATOR public.+ (`, `FOR ana SERVER other OPTIONS (`
            guard let start = words.firstIndex(where: { objectKind == "OPERATOR" ? $0.keyword == "OPERATOR" : $0.keyword == "FOR" }) else { return nil }
            let name = words[(start + 1)...].prefix { !$0.isSymbol("(") && $0.keyword != "OPTIONS" }.map(\.text)
            return Self.key(objectKind, name.map { $0.uppercased() }.starts(with: ["IF", "EXISTS"]) ? Array(name.dropFirst(2)) : name)
        default: return objectName.isEmpty ? nil : Self.key(objectKind, objectName)
        }
    }

    /// Two lists with the same words in other places are different.
    private static func key(_ kind: String, _ parts: [String]...) -> String {
        "\(kind) \(parts.map { $0.joined(separator: "\u{1}") }.joined(separator: "\u{2}"))"
    }

    /// The words of each argument of a function, without the value that it has if nobody gives one: only `CREATE` says it.
    private static func arguments(in words: [SQLToken]) -> [[String]]? {
        guard let start = words.firstIndex(where: { $0.isSymbol("(") }) else { return nil }
        var arguments: [[String]] = [[]], depth = 0, isInDefault = false
        for word in words[(start + 1)...] {
            if word.isSymbol(")"), depth == 0 { return arguments == [[]] ? [] : arguments }
            if word.isSymbol(","), depth == 0 {
                arguments.append([])
                isInDefault = false
                continue
            }
            depth += word.isSymbol("(") ? 1 : word.isSymbol(")") ? -1 : 0
            isInDefault = isInDefault || (depth == 0 && (word.keyword == "DEFAULT" || word.isSymbol("=")))
            if !isInDefault { arguments[arguments.count - 1].append(word.text) }
        }
        return nil
    }

    private func largeObject(between start: String, and end: String) -> String? {
        guard bytes.count < 200 else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix(start), text.hasSuffix(end) else { return nil }
        let number = text.dropFirst(start.count).dropLast(end.count)
        return !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber } ? String(number) : nil
    }

    /// A comma outside parentheses separates two things.
    private static func isList(_ words: [SQLToken]) -> Bool {
        var depth = 0
        return words.contains { token in
            if token.isSymbol("(") { depth += 1 } else if token.isSymbol(")") { depth -= 1 }
            return depth == 0 && token.isSymbol(",")
        }
    }

    private var words: [SQLToken] {
        guard bytes.count <= Self.maximumRead else { return [] }
        return SQLLexer.tokenize(String(decoding: bytes, as: UTF8.self), dialect: .postgres).filter { !$0.isTrivia }
    }

    // MARK: Places

    /// Where a character of the statement is in the file.
    /// - Parameter position: As the server counts: Unicode code points, from 1.
    func place(ofCharacter position: Int) -> (line: Int, column: Int) {
        var place = (line: line, column: 1)
        for scalar in String(decoding: bytes, as: UTF8.self).unicodeScalars.prefix(max(0, position - 1)) {
            place = scalar == "\n" ? (place.line + 1, 1) : (place.line, place.column + 1)
        }
        return place
    }

    /// The first line of the rows of a `COPY`.
    var firstLineOfRows: Int { line + bytes.count { $0 == 0x0A } + 1 }
}
