import DBCore

/// Follows the statements that change how the next literals are read: `SET standard_conforming_strings`, `SET sql_mode` and
/// `SET NAMES`.
struct QuotingTracker: Sendable {
    /// What a variable of the file has.
    private enum Value {
        case quoting(SQLQuoting), text(String)
        case unknown
    }

    private(set) var current: SQLQuoting
    /// What the last statement gave a value that only the server knows, so `current` can be wrong from there on.
    private(set) var unclearSettings: Set<String> = []
    private let dialect: SQLDialect
    /// `mysqldump` keeps the mode and the character set in variables, and puts them back later.
    private var saved: [String: Value] = [:]

    /// No dump has as many, and a file cannot make the table grow.
    private static let maximumVariables = 64

    init(dialect: SQLDialect) {
        self.dialect = dialect
        current = SQLQuoting(dialect: dialect)
    }

    mutating func observe(_ outline: StatementOutline) {
        unclearSettings = []
        switch dialect {
        case .postgres: observePostgres(outline)
        case .mysql: if outline.tokens.first?.keyword == "SET" { SettingChange.all(in: outline, dialect: dialect).forEach { apply($0) } }
        case .sqlite, .bigquery: break
        }
    }

    private mutating func observePostgres(_ outline: StatementOutline) {
        switch outline.tokens.first?.keyword {
        case "SET": Self.changes(in: outline, dialect: dialect).forEach { current.backslashEscapes = $0.text.map(Self.isOff) ?? false }
        case "RESET", "DISCARD":
            let target = outline.tokens.dropFirst().first?.text.lowercased()
            if target == "all" || target == "standard_conforming_strings" { current = SQLQuoting(dialect: dialect) }
        default: break
        }
    }

    /// The assignments that decide how the next literals are read, or that keep it.
    static func changes(in outline: StatementOutline, dialect: SQLDialect) -> [SettingChange] {
        guard outline.tokens.first?.keyword == "SET" else { return [] }
        return SettingChange.all(in: outline, dialect: dialect).filter { change in
            switch dialect {
            case .postgres: change.name == "standard_conforming_strings"
            case .mysql:
                switch change.scope {
                case .variable: change.readsVariable.map(followed.contains) == true
                case .session: followed.contains(change.name)
                case .global: false
                }
            case .sqlite, .bigquery: false
            }
        }
    }

    private static let followed: Set = ["sql_mode", "character_set_client"]

    private mutating func apply(_ change: SettingChange) {
        let value = value(of: change)
        switch change.scope {
        case .global: break
        case .variable: if saved.count < Self.maximumVariables || saved[change.name] != nil { saved[change.name] = value }
        case .session:
            guard Self.followed.contains(change.name) else { return }
            var quoting = SQLQuoting(dialect: dialect)
            switch value {
            case .quoting(let saved): quoting = saved
            // A number stands for a name, `0x67626B` is one, and an escape is another character.
            case .text(let text) where !text.contains("\\") && text.first?.isNumber != true:
                if change.name == "sql_mode" { quoting = SQLQuoting(sqlMode: text) } else { quoting.wideCharacters = WideCharacterSet(rawValue: text.lowercased()) }
            case .text, .unknown: unclearSettings.insert(change.name)
            }
            if change.name == "sql_mode" {
                quoting.wideCharacters = current.wideCharacters
                current = quoting
            } else {
                current.wideCharacters = quoting.wideCharacters
            }
        }
    }

    private func value(of change: SettingChange) -> Value {
        guard let variable = change.readsVariable else { return change.text.map(Value.text) ?? .unknown }
        return switch change.readsScope {
        case .variable: saved[variable] ?? .unknown
        case .session: Self.followed.contains(variable) ? .quoting(current) : .unknown
        case .global, nil: .unknown
        }
    }

    /// Postgres takes any unambiguous start of `off`, `false` and `no`.
    private static func isOff(_ value: String) -> Bool {
        let value = value.lowercased()
        return value == "0" || (value.count >= 2 && "off".hasPrefix(value)) || (!value.isEmpty && ("false".hasPrefix(value) || "no".hasPrefix(value)))
    }
}

extension SQLQuoting {
    /// `ANSI` and the names of other products are short forms that include `ANSI_QUOTES`.
    init(sqlMode: String) {
        let names = Set(sqlMode.uppercased().split(separator: ",").map { $0.filter { $0 != " " } })
        self.init(dialect: .mysql)
        backslashEscapes = !names.contains("NO_BACKSLASH_ESCAPES")
        doubleQuotesAreNames = !names.isDisjoint(with: ["ANSI_QUOTES", "ANSI", "DB2", "MAXDB", "MSSQL", "ORACLE", "POSTGRESQL"])
    }
}

/// One assignment of a `SET` statement.
struct SettingChange: Sendable, Hashable {
    enum Scope { case session, global, variable }
    var scope = Scope.session
    /// In lowercase, without `@`.
    var name = ""
    /// The value, if it is only a literal or a word.
    var text: String?
    /// The value is only this variable, in lowercase and without `@` or scope.
    var readsVariable: String?
    /// Of `readsVariable`: `.variable` for `@x`, and one of the others for `@@x`.
    var readsScope: Scope?

    /// Empty for the forms that assign nothing, such as `SET ROLE`.
    static func all(in outline: StatementOutline, dialect: SQLDialect) -> [SettingChange] {
        let tokens = outline.tokens.dropFirst().split { $0.isSymbol(",") }
        return switch dialect {
        // A comma separates the values of one setting.
        case .postgres: tokens.prefix(1).compactMap { SettingChange($0, dialect: dialect) }
        case .mysql: tokens.compactMap { SettingChange($0, dialect: dialect) }
        case .sqlite, .bigquery: []
        }
    }

    private init?(_ tokens: ArraySlice<SQLToken>, dialect: SQLDialect) {
        var rest = tokens
        while let word = rest.first?.keyword, let scope = Self.scopes[word], rest.dropFirst().first.map({ !Self.isAssignment($0) }) == true {
            self.scope = scope
            rest = rest.dropFirst()
        }
        if let characterSetName = Self.characterSetName(in: dialect), let characterSet = Self.characterSet(rest, dialect) {
            name = characterSetName
            text = characterSet
            return
        }
        guard var target = rest.popFirst() else { return nil }
        // `@@session . sql_mode` is the same as without the blanks.
        while target.text.hasPrefix("@@"), let next = rest.first, next.isSymbol(".") || target.text.hasSuffix(".") {
            target = SQLToken(kind: target.kind, range: target.range, text: target.text + next.text, defect: target.defect)
            rest = rest.dropFirst()
        }
        guard let mark = rest.first, Self.isAssignment(mark) else { return nil }
        if target.kind == .variable {
            scope = Self.scope(of: target)
            name = Self.variableName(target)
        } else {
            name = (target.name(in: dialect) ?? target.text).lowercased()
        }
        let value = rest.dropFirst()
        guard let only = value.first, value.count == 1 else { return }
        switch only.kind {
        case .variable: (readsVariable, readsScope) = (Self.variableName(only), Self.scope(of: only))
        case .string: text = only.literalText
        case .word, .number: text = only.text
        case .quotedIdentifier: text = only.name(in: dialect)
        default: break
        }
    }

    private static let scopes: [String: Scope] = [
        "SESSION": .session, "LOCAL": .session, "GLOBAL": .global, "PERSIST": .global, "PERSIST_ONLY": .global,
    ]

    /// The setting that `SET NAMES` changes.
    private static func characterSetName(in dialect: SQLDialect) -> String? {
        switch dialect {
        case .postgres: "client_encoding"
        case .mysql: "character_set_client"
        case .sqlite, .bigquery: nil
        }
    }

    /// `NAMES utf8mb4 COLLATE …`, `CHARACTER SET 'utf8mb4'`. They also change what the server sends, which does not matter here.
    private static func characterSet(_ tokens: ArraySlice<SQLToken>, _ dialect: SQLDialect) -> String? {
        let head = switch tokens.first?.keyword {
        case "NAMES", "CHARSET": 1
        case "CHARACTER" where tokens.dropFirst().first?.keyword == "SET": 2
        case "CHAR" where dialect.has(.mysqlCommands) && tokens.dropFirst().first?.keyword == "SET": 2
        default: tokens.count
        }
        guard let value = tokens.dropFirst(head).first else { return nil }
        return switch value.kind {
        case .string, .word: value.literalText
        case .quotedIdentifier: value.name(in: dialect)
        default: nil
        }
    }

    private static func isAssignment(_ token: SQLToken) -> Bool { token.isSymbol("=") || token.isSymbol(":=") || token.keyword == "TO" }

    private static func scope(of variable: SQLToken) -> Scope {
        guard variable.text.hasPrefix("@@") else { return .variable }
        return variable.text.dropFirst(2).split(separator: ".").first.flatMap { scopes[$0.uppercased()] } ?? .session
    }

    /// `@@SESSION.sql_mode` and `@'x'` as `sql_mode` and `x`.
    private static func variableName(_ token: SQLToken) -> String {
        let name = token.text.lowercased().drop { $0 == "@" }.filter { !"`'\"".contains($0) }
        guard token.text.hasPrefix("@@") else { return String(name) }
        return String(name[(name.lastIndex(of: ".").map(name.index(after:)) ?? name.startIndex)...])
    }
}

extension SQLToken {
    /// What is between the quotes of a string, or the token itself. Escapes stay as they are.
    var literalText: String {
        guard kind == .string, let mark = text.first(where: { $0 == "'" || $0 == "\"" }), let open = text.firstIndex(of: mark), text.last == mark,
              text.index(after: open) < text.endIndex else { return text }
        return String(text[text.index(after: open)..<text.index(before: text.endIndex)])
    }
}
