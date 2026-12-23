import DBCore

/// How a statement is written, as far as finding a credential goes. Every field is needed: a dialect that forgets one does not compile.
struct StatementDialect: Sendable {
    enum LineComment { case dashes, hashOrDashes, slashes
        /// `--` needs no blank after it.
        case hashOrPlainDashes
    }

    /// It has `CREATE USER … PASSWORD`, and lists of columns with their values by position.
    var isSQL: Bool
    /// `'it''s'`
    var doublesQuotes: Bool
    /// `'''…'''` and `"""…"""`
    var hasTripleQuotes: Bool
    /// `[x]` is a name.
    var bracketsAreNames: Bool
    /// What can be right before the quote of a string, in lowercase.
    var stringPrefixes: Set<String>
    /// `\'` in a string, and in what else is between double quotes.
    var stringsHaveBackslashes: Bool
    /// `"x"` is a name and not a string.
    var doubleQuotesAreNames: Bool
    /// `` `x` ``
    var backticks: StatementScanner.Token.Kind?
    var backticksHaveBackslashes: Bool
    /// `$tag$…$tag$`
    var hasDollarQuotes: Bool
    /// `_utf8mb4'x'`
    var hasCharacterSetPrefixes: Bool
    /// `/*! … */` runs.
    var hasExecutableComments: Bool
    var nestsComments: Bool
    var lineComment: LineComment
    /// `db.auth("ada", "secret")`
    var authTakesSecret: Bool
    /// `PRAGMA key = 'secret'`, `ATTACH 'x' AS y KEY 'secret'`: the key of an encrypted file.
    var hasDatabaseKeys: Bool

    static let postgres = Self(
        isSQL: true, doublesQuotes: true, hasTripleQuotes: false, bracketsAreNames: false, stringPrefixes: ["e", "n", "b", "x"], stringsHaveBackslashes: false,
        doubleQuotesAreNames: true, backticks: nil, backticksHaveBackslashes: false, hasDollarQuotes: true, hasCharacterSetPrefixes: false,
        hasExecutableComments: false, nestsComments: true, lineComment: .dashes, authTakesSecret: false, hasDatabaseKeys: false)
    static let mysql = Self(
        isSQL: true, doublesQuotes: true, hasTripleQuotes: false, bracketsAreNames: false, stringPrefixes: ["e", "n", "b", "x"], stringsHaveBackslashes: true,
        doubleQuotesAreNames: false, backticks: .identifier, backticksHaveBackslashes: false, hasDollarQuotes: false, hasCharacterSetPrefixes: true,
        hasExecutableComments: true, nestsComments: false, lineComment: .hashOrDashes, authTakesSecret: false, hasDatabaseKeys: false)
    static let sqlite = Self(
        isSQL: true, doublesQuotes: true, hasTripleQuotes: false, bracketsAreNames: true, stringPrefixes: ["x"], stringsHaveBackslashes: false,
        doubleQuotesAreNames: true, backticks: .identifier, backticksHaveBackslashes: false, hasDollarQuotes: false, hasCharacterSetPrefixes: false,
        hasExecutableComments: false, nestsComments: false, lineComment: .dashes, authTakesSecret: false, hasDatabaseKeys: true)
    /// SQLite takes `"x"` for a string when nothing has that name, and only it knows.
    static let sqliteWithTextInDoubleQuotes = {
        var dialect = sqlite
        dialect.doubleQuotesAreNames = false
        return dialect
    }()
    static let bigquery = Self(
        isSQL: true, doublesQuotes: false, hasTripleQuotes: true, bracketsAreNames: false, stringPrefixes: ["r", "b", "rb", "br"], stringsHaveBackslashes: true,
        doubleQuotesAreNames: false, backticks: .identifier, backticksHaveBackslashes: true, hasDollarQuotes: false, hasCharacterSetPrefixes: false,
        hasExecutableComments: false, nestsComments: false, lineComment: .hashOrPlainDashes, authTakesSecret: false, hasDatabaseKeys: false)
    static let mongo = Self(
        isSQL: false, doublesQuotes: false, hasTripleQuotes: false, bracketsAreNames: false, stringPrefixes: [], stringsHaveBackslashes: true,
        doubleQuotesAreNames: false, backticks: .string, backticksHaveBackslashes: true, hasDollarQuotes: false, hasCharacterSetPrefixes: false,
        hasExecutableComments: false, nestsComments: false, lineComment: .slashes, authTakesSecret: true, hasDatabaseKeys: false)

    /// Every way to read a statement whose engine is not known. What any of them takes for a secret is removed.
    static let all = [postgres, mysql, sqlite, sqliteWithTextInDoubleQuotes, bigquery, mongo]

    static func readings(of engine: Engine?) -> [StatementDialect] {
        switch engine {
        case .postgres: [postgres]
        case .mysql: [mysql]
        case .mongodb: [mongo]
        case .sqlite: [sqlite, sqliteWithTextInDoubleQuotes]
        case .bigquery: [bigquery]
        case .redis, .memcached: []
        case nil: all
        }
    }
}
