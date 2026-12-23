import DBCore

/// What a dialect has that `SQLAnalyzer` must look for. Each one lists its own in a file of its own, next to its functions. What is not in
/// the list is missing, and never means that the dialect does as another one.
///
/// A rule with more than two forms is an exhaustive `switch` instead.
struct PolicyFeatures: OptionSet, Sendable {
    let rawValue: UInt32


    // MARK: Statements

    /// `DELIMITER xx` lines, which are for the client.
    static let delimiterLines = Self(rawValue: 1 << 1)
    /// `DESCRIBE t`, also as `EXPLAIN t`.
    static let describe = Self(rawValue: 1 << 2)
    /// `COMMENT ON`
    static let comments = Self(rawValue: 1 << 3)
    /// `RESET MASTER`
    static let binaryLogs = Self(rawValue: 1 << 4)
    /// `VALUES (1)`
    static let valuesStatement = Self(rawValue: 1 << 15)
    /// `TABLE t`
    static let tableStatement = Self(rawValue: 1 << 16)
    /// `PRAGMA x`, and tables that are functions.
    static let pragmas = Self(rawValue: 1 << 17)

    // MARK: Clauses

    /// `WITH … SEARCH DEPTH FIRST BY a SET b`
    static let searchClause = Self(rawValue: 1 << 5)
    /// `@a := 1`
    static let assignments = Self(rawValue: 1 << 6)
    /// `VALUES ROW(1, 2)`
    static let valuesRow = Self(rawValue: 1 << 7)
    /// `LOCK IN SHARE MODE`
    static let lockInShareMode = Self(rawValue: 1 << 8)
    /// `SELECT … PROCEDURE f()`
    static let procedureClause = Self(rawValue: 1 << 9)
    /// `NEXT VALUE FOR s`
    static let nextValue = Self(rawValue: 1 << 10)
    /// `||` can be an `OR`.
    static let pipesAreOr = Self(rawValue: 1 << 11)
    /// `/*+ … */` can change a setting.
    static let hints = Self(rawValue: 1 << 18)
    /// `FROM t |> WHERE a = 1`
    static let pipes = Self(rawValue: 1 << 19)
    /// `[1, 2]`
    static let arrayLiterals = Self(rawValue: 1 << 20)
    /// `WITH(a AS 1, a + 1)`, `WITH OFFSET`, `WITH DEPTH`
    static let withExpressions = Self(rawValue: 1 << 21)
    /// `#legacySQL` in the first line changes the dialect.
    static let legacyMarker = Self(rawValue: 1 << 22)

    // MARK: Functions

    /// `NET.HOST(a)`: the functions of the server have a path too.
    static let functionPaths = Self(rawValue: 1 << 23)
    /// `(value).name` calls a function.
    static let attributeCalls = Self(rawValue: 1 << 12)
    /// `"LOWER"` is not `lower`.
    static let exactFunctionNames = Self(rawValue: 1 << 13)
    /// Some servers find functions ignoring the accents.
    static let unaccentedFunctionNames = Self(rawValue: 1 << 14)
}

extension SQLDialect {
    private var policy: PolicyFeatures {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        }
    }

    func has(_ feature: PolicyFeatures) -> Bool { policy.contains(feature) }

    var functions: FunctionCatalog {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        }
    }
}
