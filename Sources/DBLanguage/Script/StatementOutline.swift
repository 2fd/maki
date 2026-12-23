import DBCore

/// What a statement of a script is about, gathered while it is read and in constant memory, however long the statement is.
/// The units of a script are bytes of UTF-8. For the comments that run in MySQL, see `StatementReadings`.
struct StatementOutline: Sendable, Hashable {
    private static let maximumTokens = 64, maximumNames = 16, maximumParents = 64, maximumLength = 1_024

    /// The first tokens, without comments nor what is inside parentheses.
    private(set) var tokens: [SQLToken] = []
    /// There are more than `tokens` has.
    private(set) var isTruncated = false
    /// The functions that it calls in the values of an `INSERT` and after `SET`, `WHERE` or `RETURNING`: names before parentheses that are
    /// inside other ones or after those words.
    private(set) var calls: [String] = []
    /// There are more than `calls` has.
    private(set) var hasMoreCalls = false
    /// What follows each `LANGUAGE`.
    private(set) var languages: [SQLToken] = []
    /// The words of `notedWords` that the statement has anywhere, and the ones of `outerWords` that it has outside parentheses.
    private(set) var words: Set<String> = []
    /// `INSERT … ON CONFLICT … DO UPDATE` or `… ON DUPLICATE KEY UPDATE`.
    private(set) var updatesOnConflict = false
    /// Postgres: the first word of a statement inside this one, if it is not one of those that a body or a rule can have.
    private(set) var foreignVerb: String?
    /// `CASCADE` for what depends on something else, not the one of `ON DELETE CASCADE`.
    private(set) var cascades = false
    /// The first tokens of what follows each comma of an `ALTER`, as in `ALTER TABLE t ADD a int, DROP b`.
    private(set) var laterActions: [[SQLToken]] = []
    /// There are more than `laterActions` has.
    private(set) var hasMoreActions = false
    /// What the parentheses after `INHERITS` have, or in MySQL the ones after `UNION =`.
    private(set) var parents: [SQLToken] = []
    /// There are more than `parents` has.
    private(set) var hasMoreParents = false
    private var foundNames = StatementNames(), role = StatementNames.Role()
    var names: StatementNames { foundNames.finished(role) }
    /// Of a statement that creates a function or a procedure.
    private(set) var routine: RoutineCode?
    /// The first token inside parentheses.
    private(set) var firstArgument: SQLToken?
    /// How many parentheses it opens.
    private(set) var groups = 0
    private var depth = 0
    private var isAfterLanguage = false
    private var isAfterSemicolon = false
    private var isAfterComma = false
    /// After a dot, or a word that gives the next one another meaning.
    private var isAfterAction = false
    private var isInAction = false
    private var isInParents = false
    private var isAfterUnion = false
    /// `ALTER TABLE ONLY (a)` is the same as without the parentheses.
    private var isInOnly = false
    private var isInExpression = false

    private static let notedWords: Set = ["SELECT", "CONCURRENTLY", "OUTFILE", "DUMPFILE", "SONAME", "DELETE", "MERGE", "UPDATE"]
    /// They can go before parentheses, and no function has their name without quotes.
    private static let operators: Set = [
        "ALL", "AND", "ANY", "AS", "BETWEEN", "CASE", "DISTINCT", "ELSE", "EXISTS", "FROM", "IN", "NOT", "ON", "OR", "RETURNING", "ROW", "SOME", "THEN", "VALUES", "WHEN",
        "WHERE", "WITH",
    ]
    private static let maximumActions = 64, maximumActionTokens = 8
    private static let outerWords: Set = ["ATTACH", "CONFLICT", "CONVERT", "DROP", "DUPLICATE", "EXCHANGE", "INHERIT", "RENAME", "TRUNCATE"]
    private static let routineWords: Set = ["FUNCTION", "PACKAGE", "PROCEDURE"]
    private static let innerVerbs: Set = ["SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "WITH", "VALUES", "TABLE", "RETURN", "NOTIFY", "END"]

    var isEmpty: Bool { tokens.isEmpty }

    /// - Parameter offset: What to add to an index of the scanner to get an offset in the statement.
    mutating func observe(_ lexeme: SQLScanner.Lexeme, in scanner: SQLScanner, offset: Int) {
        let units = scanner.units, isPunctuation = lexeme.kind == .punctuation, first = units[lexeme.range.lowerBound]
        let name = foundNames.observe(lexeme, in: scanner, role), wasAfterAction = isAfterAction, wasAfterUnion = isAfterUnion
        routine?.observe(lexeme, in: scanner)
        if isAfterComma {
            let isAlter = role.isDefinition && !role.isCreate
            isInAction = isAlter && laterActions.count < Self.maximumActions
            if isInAction { laterActions.append([]) } else if isAlter { hasMoreActions = true }
        }
        isAfterUnion = false
        (isAfterComma, isAfterAction) = (false, false)
        if isAfterSemicolon, foreignVerb == nil, scanner.dialect.has(.severalStatements), lexeme.kind == .word {
            let verb = units.keyword(in: lexeme.range.prefix(Self.maximumLength))
            if !Self.innerVerbs.contains(verb) { foreignVerb = verb }
        }
        isAfterSemicolon = isPunctuation && first == .semicolon
        if isPunctuation, first == .openParen {
            if depth == 0, scanner.dialect.has(.inheritance), !isTruncated, tokens.last?.keyword == "ONLY" { return isInOnly = true }
            if depth == 0 { add(lexeme, in: units, offset) }
            if wasAfterUnion { isInParents = true }
            if let name, depth > 0 || (isInExpression && name.uppercased() != "SET"), !Self.operators.contains(name.uppercased()), !calls.contains(name) {
                if calls.count < Self.maximumNames { calls.append(name) } else { hasMoreCalls = true }
            }
            depth += 1
            groups += 1
            return
        }
        if isPunctuation, first == .closeParen {
            if isInOnly, depth == 0 { return isInOnly = false }
            depth = max(0, depth - 1)
            if depth == 0 {
                isInParents = false
                add(lexeme, in: units, offset)
            }
            return
        }
        if isInParents, depth == 1 {
            if parents.count < Self.maximumParents { parents.append(token(lexeme, in: units, offset)) } else { hasMoreParents = true }
        }
        if firstArgument == nil, depth == 1 { firstArgument = token(lexeme, in: units, offset) }
        if isAfterLanguage, languages.count < Self.maximumNames { languages.append(token(lexeme, in: units, offset)) }
        isAfterLanguage = false
        // Rows are full of `NULL`, so nothing shorter than these words is worth a string.
        if lexeme.kind == .word, ((depth == 0 ? 3 : 5)...12).contains(lexeme.range.count) {
            let word = units.keyword(in: lexeme.range)
            if depth == 0, word == "UPDATE", words.contains("CONFLICT") || words.contains("DUPLICATE") {
                updatesOnConflict = true
                isInExpression = true
            }
            if Self.notedWords.contains(word) || (depth == 0 && Self.outerWords.contains(word)) { words.insert(word) }
            if word == "SELECT" { role.hasQuery = true }
            if depth == 0, role.isCreate, word == "INDEX" { role.isIndex = true }
            if depth == 0 { observe(outerWord: word, wasAfterAction, scanner.dialect) }
        }
        guard depth == 0 else { return }
        if wasAfterUnion, lexeme.kind == .operator, first == .equal { isAfterUnion = true }
        if isPunctuation {
            isAfterComma = first == .comma
            isAfterAction = first == .dot
            if isAfterComma { isInAction = false }
        }
        add(lexeme, in: units, offset)
        if routine == nil, role.isCreate, !isTruncated, let word = tokens.last?.keyword, Self.routineWords.contains(word),
           Self.routineWords.contains(where: StatementSubject(self, dialect: scanner.dialect).kind.hasPrefix) { routine = RoutineCode() }
    }

    private mutating func observe(outerWord word: String, _ wasAfterAction: Bool, _ dialect: SQLDialect) {
        switch word {
        case "LANGUAGE": isAfterLanguage = true
        // Not the ones of `CHARACTER SET` and `ON UPDATE SET NULL`.
        case "SET" where !wasAfterAction: isInExpression = true
        case "WHERE", "RETURNING": isInExpression = true
        case "CHARACTER", "DELETE", "UPDATE": isAfterAction = true
        case "CASCADE" where !wasAfterAction: cascades = true
        case "INHERITS": isInParents = true
        case "UNION" where dialect.has(.mergeTables) && role.isDefinition: isAfterUnion = true
        default: break
        }
    }

    /// Something outside parentheses.
    private mutating func add(_ lexeme: SQLScanner.Lexeme, in units: [UInt16], _ offset: Int) {
        let hasPlace = tokens.count < Self.maximumTokens, isWanted = isInAction && laterActions[laterActions.count - 1].count < Self.maximumActionTokens
        isTruncated = isTruncated || !hasPlace
        guard hasPlace || isWanted else { return }
        let token = token(lexeme, in: units, offset)
        if tokens.isEmpty {
            role.isCreate = token.keyword == "CREATE"
            role.isDefinition = role.isCreate || token.keyword == "ALTER"
        }
        if hasPlace { tokens.append(token) }
        if isWanted { laterActions[laterActions.count - 1].append(token) }
    }

    private func token(_ lexeme: SQLScanner.Lexeme, in units: [UInt16], _ offset: Int) -> SQLToken {
        SQLToken(kind: lexeme.kind, range: (lexeme.range.lowerBound + offset)..<(lexeme.range.upperBound + offset),
                 text: text(of: lexeme.range, in: units), defect: lexeme.defect)
    }

    private func text(of range: Range<Int>, in units: [UInt16]) -> String {
        units.utf8Text(in: range.prefix(Self.maximumLength))
    }
}
