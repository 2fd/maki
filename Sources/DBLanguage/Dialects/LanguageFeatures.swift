import DBCore

/// What a dialect has, for the code that several of them share. Each one lists its own in a file of its own, and what is not in the list
/// is missing: it never means that the dialect does as another one.
///
/// A rule with more than two forms is an exhaustive `switch` instead. The lexers are in `SQLScanner+….swift`.
struct LanguageFeatures: OptionSet, Sendable {
    let rawValue: UInt64

    /// Its dumps are SQL files that this app can read and restore. Without it, `SQLScriptReader` refuses them.
    static let scripts = Self(rawValue: 1 << 0)

    // MARK: Lexer and splitter

    /// A backslash escapes the next character of a plain string, unless a setting says otherwise.
    static let backslashEscapes = Self(rawValue: 1 << 1)
    /// A name without quotes is the same as in small letters.
    static let foldedNames = Self(rawValue: 1 << 2)
    /// Names with escapes, `U&"…"`, which nobody can read without the end of the statement.
    static let unicodeNames = Self(rawValue: 1 << 3)
    /// `DELIMITER xx`, and the other commands of `mysql` at the start of a statement.
    static let mysqlCommands = Self(rawValue: 1 << 4)
    /// The commands of `psql`: a backslash and a word.
    static let psqlCommands = Self(rawValue: 1 << 5)
    /// `CREATE TRIGGER … BEGIN …; END`, and `EXPLAIN` before it.
    static let triggerBodies = Self(rawValue: 1 << 28)
    /// `BEGIN … END`, `IF`, `LOOP` and the others are statements, and `DECLARE` makes a script of everything after it.
    static let scriptBlocks = Self(rawValue: 1 << 29)
    /// `` `project.dataset.table` `` is a path, and `my-project.dataset.table` needs no quotes.
    static let pathsInNames = Self(rawValue: 1 << 30)
    /// `FROM t |> WHERE a = 1`
    static let pipes = Self(rawValue: 1 << 31)

    // MARK: Statements of a script

    /// `COPY … FROM stdin`, with the rows after the statement.
    static let copy = Self(rawValue: 1 << 6)
    /// A file is text and nothing else. `mysqldump` writes the value of a `BLOB` as it is.
    static let textScripts = Self(rawValue: 1 << 7)
    /// The server runs every statement of what it gets, so one can hide in the body of another.
    static let severalStatements = Self(rawValue: 1 << 8)
    /// The body of a routine is a string.
    static let bodiesInStrings = Self(rawValue: 1 << 9)
    /// A routine only runs when something calls it, so creating it calls nothing.
    static let storedRoutines = Self(rawValue: 1 << 10)
    /// `CREATE SEQUENCE` is only for some of the servers that share the dialect.
    static let sequencesInSomeServers = Self(rawValue: 1 << 11)
    /// `ANALYZE UPDATE …` runs the statement.
    static let analyzeStatement = Self(rawValue: 1 << 12)
    /// `REPLACE INTO a`
    static let replaceStatement = Self(rawValue: 1 << 13)
    /// `ALTER ALGORITHM=MERGE DEFINER=a VIEW v`, `CREATE AGGREGATE FUNCTION f`
    static let definitionOptions = Self(rawValue: 1 << 14)
    /// `ALTER TABLE a WAIT 5 …`
    static let alterWaits = Self(rawValue: 1 << 15)
    /// `ALTER TABLE a ALTER CHECK c NOT ENFORCED`
    static let alterChecks = Self(rawValue: 1 << 27)
    /// `INSERT OR REPLACE INTO a`, `UPDATE OR IGNORE a`
    static let conflictClauses = Self(rawValue: 1 << 32)
    /// `CREATE VIRTUAL TABLE a USING fts5(b)`
    static let virtualTables = Self(rawValue: 1 << 33)

    // MARK: Names

    /// `SET search_path`: a list of schemas where the names without one are.
    static let searchPath = Self(rawValue: 1 << 16)
    /// `CREATE SCHEMA` makes a part of the database, and not another database.
    static let schemas = Self(rawValue: 1 << 17)
    /// The name before the dot is a database, which can be another one than the one of the restore.
    static let databasesInNames = Self(rawValue: 1 << 18)
    /// An index is in the schema of its table, and has a name of its own there.
    static let indexesInSchemas = Self(rawValue: 1 << 19)
    /// `CREATE TABLE 'a' (b)`
    static let stringsAreNames = Self(rawValue: 1 << 34)
    /// `sqlite_sequence`: a dump fills tables that the engine makes by itself.
    static let internalTables = Self(rawValue: 1 << 35)

    // MARK: Effects

    /// `CASCADE` also takes away what depends on something. Where it is missing, the word is read and does nothing.
    static let cascade = Self(rawValue: 1 << 20)
    /// `ONLY`, `INHERITS`, `PARTITION OF` and `ATTACH PARTITION`: the rows of a table can be of another one.
    static let inheritance = Self(rawValue: 1 << 21)
    /// `ENGINE=MERGE UNION=(a, b)`: a table that joins the rows of others.
    static let mergeTables = Self(rawValue: 1 << 22)
    /// `ALTER TABLE a DROP PARTITION p`, `EXCHANGE PARTITION`, `TRUNCATE PARTITION`
    static let partitionActions = Self(rawValue: 1 << 23)
    /// The dump puts a table in the place of each view until it creates the view.
    static let tablesForViews = Self(rawValue: 1 << 24)
    /// `SELECT set_config(…)`, `SELECT lo_unlink(…)`: functions that change something, called by a dump.
    static let callsInDumps = Self(rawValue: 1 << 25)
    /// `COMMIT` and what else ends a transaction matter, because a restore is one.
    static let restoresInTransaction = Self(rawValue: 1 << 26)
}

extension SQLDialect {
    var features: LanguageFeatures {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        }
    }

    func has(_ feature: LanguageFeatures) -> Bool { features.contains(feature) }

    var vocabulary: SQLVocabulary {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        }
    }

    /// Longer names are cut, or not accepted.
    var longestName: Int {
        switch self {
        case .postgres: 63
        case .mysql: 256
        case .sqlite, .bigquery: .max
        }
    }
}

/// Words that the editor offers and colors.
struct SQLVocabulary: Sendable {
    /// In uppercase.
    let keywords: [String]
    let functions: [String]
    let keywordSet: Set<String>

    init(keywords: String, functions: String) {
        self.init(keywords: Vocabulary.words(keywords), functions: Vocabulary.words(functions))
    }

    init(keywords: [String], functions: [String]) {
        self.keywords = keywords
        self.functions = functions
        keywordSet = Set(keywords)
    }
}
