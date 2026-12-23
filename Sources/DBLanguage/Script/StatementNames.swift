/// The names of a statement that run code when the server gets to them, gathered in constant memory.
struct StatementNames: Sendable, Hashable {
    /// What the statement is, by the words that were read so far.
    struct Role: Sendable, Hashable {
        /// `CREATE` or `ALTER`
        var isDefinition = false
        var isCreate = false
        /// `CREATE INDEX`
        var isIndex = false
        var hasQuery = false
    }

    /// `a`, `a.b` or `a.b.c`.
    private struct Name: Sendable, Hashable {
        var first = "", last = ""
        /// The part before the last one.
        var qualifier: String?
        /// The word before it, or `=`.
        var lead: String?
        var isAfterDot = false
        var isSequence = false
    }

    /// Each name before parentheses, by its last part. See `key`.
    private(set) var called: Set<Int> = []
    /// Postgres: the last two parts of the other names with a dot. `u.f` is `f(u)`, if `f` is a function.
    private(set) var mentioned: Set<[String]> = []
    /// There are more than the ones above.
    private(set) var isCut = false
    /// MySQL: `other.f` for each database whose functions or sequences it uses.
    private(set) var databases: [String: String] = [:]
    private(set) var hasMoreDatabases = false
    private var current: Name?
    private var isAfterEqual = false
    /// The name before the dot is a database: see `LanguageFeatures.databasesInNames`.
    private var namesDatabases = false
    /// `NEXTVAL(other.s)`
    private var isSequenceNext = false

    /// More functions than any real definition has.
    private static let maximum = 1_024, maximumDatabases = 16, maximumLength = 1_024
    private static let sequenceFunctions: Set = ["LASTVAL", "NEXTVAL", "SETVAL"]
    /// What follows them is the name of a table, and the parentheses are for its columns.
    private static let placeWords: Set = [
        "AGGREGATE", "DELAYED", "EXISTS", "HIGH_PRIORITY", "IGNORE", "INDEX", "INSERT", "INTO", "LOW_PRIORITY", "OF", "REFERENCES", "REPLACE", "TABLE", "VIEW",
    ]

    /// - Returns: The name before the parentheses that the lexeme opens, as it is written.
    mutating func observe(_ lexeme: SQLScanner.Lexeme, in scanner: SQLScanner, _ role: Role) -> String? {
        let units = scanner.units, first = units[lexeme.range.lowerBound]
        namesDatabases = scanner.dialect.has(.databasesInNames)
        // With an `sql_mode` that this app does not know, what looks like a string can be a name.
        let isName = lexeme.kind == .word || lexeme.kind == .quotedIdentifier || (namesDatabases && lexeme.kind == .string && first == .doubleQuote)
        let wasAfterEqual = isAfterEqual, wasInSequence = isSequenceNext
        (isAfterEqual, isSequenceNext) = (false, false)
        switch lexeme.kind {
        case .punctuation where first == .dot:
            if current == nil { current = Name() }
            current?.isAfterDot = true
        case _ where isName:
            let text = units.utf8Text(in: lexeme.range.prefix(Self.maximumLength))
            if var name = current, name.isAfterDot {
                (name.qualifier, name.last, name.isAfterDot) = (name.last, text, false)
                current = name
            } else {
                let lead = wasAfterEqual ? "=" : current?.last
                finish(role)
                current = Name(first: text, last: text, lead: lead, isSequence: wasInSequence)
            }
        case .punctuation where first == .openParen:
            guard let name = current, !name.isAfterDot else { break }
            current = nil
            if !Self.isPlace(name, role) {
                call(name.last)
                if namesDatabases, name.qualifier != nil { use(name) }
            }
            isSequenceNext = namesDatabases && name.qualifier == nil && Self.sequenceFunctions.contains(name.last.uppercased())
            return name.last
        default:
            finish(role)
            current = nil
            isAfterEqual = lexeme.kind == .operator && lexeme.range.count == 1 && first == .equal
        }
        return nil
    }

    /// With the last name of the statement too.
    func finished(_ role: Role) -> StatementNames {
        var names = self
        names.finish(role)
        return names
    }

    private mutating func finish(_ role: Role) {
        guard let name = current, !name.isAfterDot else { return }
        // `NEXT VALUE FOR other.s`. MariaDB writes the database in the default of a column, and that does not run when the table is created.
        if namesDatabases, name.qualifier != nil, !role.isDefinition || role.hasQuery, name.isSequence || name.lead?.uppercased() == "FOR" { use(name) }
        guard role.isDefinition else { return }
        // `CREATE OPERATOR + (FUNCTION = f, …)`
        if name.lead == "=" { call(name.last) }
        guard !namesDatabases, let qualifier = name.qualifier else { return }
        guard mentioned.count < Self.maximum else { return isCut = true }
        mentioned.insert([qualifier, name.last])
    }

    private mutating func call(_ name: String) {
        guard called.count < Self.maximum, let key = Self.key(of: name) else { return isCut = true }
        called.insert(key)
    }

    /// Something of a database.
    private mutating func use(_ name: Name) {
        let database = Self.plain(name.first)
        guard databases[database] == nil else { return }
        guard databases.count < Self.maximumDatabases else { return hasMoreDatabases = true }
        databases[database] = "\(database).\(Self.plain(name.last))"
    }

    private static func isPlace(_ name: Name, _ role: Role) -> Bool {
        guard let lead = name.lead?.uppercased() else { return false }
        // `CREATE INDEX i ON a (b)`, and not `… JOIN b ON f (b.c)`.
        return placeWords.contains(lead) || (lead == "ON" && role.isIndex && !role.hasQuery)
    }

    // MARK: Text of a name

    /// Two names with the same one can be the same for the server. Only ASCII letters change, and quotes do not count, so it can only
    /// join names that are different. `nil` for `U&"…"`, which nobody can read here.
    static func key(of name: String) -> Int? {
        if name.utf8.prefix(3).map({ $0 | 0x20 }) == Array("u&\"".utf8) { return nil }
        return key(of: plain(name).utf8.lazy.map(UInt16.init))
    }

    static func key(of units: some Sequence<UInt16>) -> Int {
        var hasher = Hasher()
        for unit in units { hasher.combine(unit.lowercasedASCII) }
        return hasher.finalize()
    }

    /// Without its quotes.
    private static func plain(_ name: String) -> String {
        guard let mark = name.utf8.first, [UInt8(ascii: "`"), UInt8(ascii: "\"")].contains(mark), name.utf8.count > 1 else { return name }
        var isPair = false
        return String(decoding: name.utf8.dropFirst().dropLast().filter { byte in
            isPair = byte == mark && !isPair
            return !isPair
        }, as: UTF8.self)
    }
}

/// What the code of a function can do, by its words and in constant memory. The code can be in any language, so nobody reads its comments
/// and strings apart.
struct RoutineCode: Sendable, Hashable {
    /// It has a word that changes or deletes data, or it cannot be read.
    private(set) var changesData = false
    /// The words that can be the name of another function. See `StatementNames.key`.
    private(set) var words: Set<Int> = []
    private(set) var takesArguments = false
    private var isInArguments: Bool?
    private var isAfterReplace = false

    private static let maximumWords = 1_024
    private static let writers: Set = ["ALTER", "CALL", "COPY", "DELETE", "DROP", "EXECUTE", "INSERT", "LOAD", "MERGE", "TRUNCATE", "UPDATE"]
    /// Of functions that run the text that they get, or that write files and large objects.
    private static let writingPrefixes = ["DBLINK", "LO_", "QUERY_TO_XML", "SPI_"]

    mutating func observe(_ lexeme: SQLScanner.Lexeme, in scanner: SQLScanner) {
        let units = scanner.units, first = units[lexeme.range.lowerBound], isOpening = lexeme.kind == .punctuation && first == .openParen
        // `REPLACE INTO a`, and not the function.
        if isAfterReplace, !isOpening { changesData = true }
        isAfterReplace = false
        if isOpening { return isInArguments = isInArguments ?? true }
        if isInArguments == true {
            if lexeme.kind == .punctuation, first == .closeParen { isInArguments = false } else { takesArguments = true }
        }
        guard !changesData else { return }
        switch lexeme.kind {
        case .word:
            isAfterReplace = scanner.dialect.has(.replaceStatement) && lexeme.range.count == 7 && units.keyword(in: lexeme.range) == "REPLACE"
            add(lexeme.range, of: units)
        case .quotedIdentifier: add((lexeme.range.lowerBound + 1)..<max(lexeme.range.lowerBound + 1, lexeme.range.upperBound - 1), of: units)
        case .string where scanner.dialect.has(.bodiesInStrings): read(lexeme.range, of: units, hasEscapes: scanner.quoting.backslashEscapes)
        default: break
        }
    }

    private mutating func read(_ text: Range<Int>, of units: [UInt16], hasEscapes: Bool) {
        // `E'\x44ELETE'`, `U&'\0044ELETE'`
        let first = units[text.lowerBound]
        if hasEscapes && first == .quote || first != .quote && first != .dollar, units[text].contains(.backslash) || first.lowercasedASCII == 0x75 { return changesData = true }
        var index = text.lowerBound
        while index < text.upperBound, !changesData {
            guard units[index].isWordPart else { index += 1; continue }
            let start = index
            while index < text.upperBound, units[index].isWordPart { index += 1 }
            add(start..<index, of: units)
        }
    }

    private mutating func add(_ word: Range<Int>, of units: [UInt16]) {
        // Longer than any name.
        guard !word.isEmpty, word.count < 256 else { return }
        if units[word.lowerBound].isASCIILetter {
            let text = units.keyword(in: word)
            if Self.writers.contains(text) || Self.writingPrefixes.contains(where: text.hasPrefix) { return changesData = true }
        }
        words.insert(StatementNames.key(of: units[word]))
        if words.count > Self.maximumWords { changesData = true }
    }
}
