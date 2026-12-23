import DBCore

/// What surrounds the cursor in SQL text, for completion. Best effort: the text is usually incomplete.
public struct SQLContext: Sendable, Hashable {
    public enum Clause: Sendable, Hashable {
        /// Nothing written yet: a statement keyword fits here.
        case statement
        case select, from, on, `where`, groupBy, having, orderBy, limit, set, values, returning
        /// The name of a table after `INSERT INTO`, `UPDATE`, `DROP TABLE` and similar.
        case tableName
        /// The column list of an `INSERT`.
        case insertColumns
        /// Inside a string or a comment: nothing to complete.
        case literal
        case other
    }

    public struct Table: Sendable, Hashable {
        /// What is before the schema: the project of `` `project.dataset.table` ``.
        public let catalog: String?
        public let schema: String?
        /// For a subquery or a table function, its alias.
        public let name: String
        public let alias: String?
        /// True for subqueries and table functions, whose columns are not in the catalog.
        public let isDerived: Bool

        /// The name that qualifies its columns.
        public var label: String { alias ?? name }
    }

    public let clause: Clause
    /// Tables of the query around the cursor, and then those of the outer queries. Includes the ones after the cursor.
    public let tables: [Table]
    /// Names defined by `WITH`.
    public let commonTableExpressions: [String]
    /// Names before the last dot: `["public", "users"]` for `public.users.na`.
    public let qualifier: [String]
    /// What is written of the current word.
    public let prefix: String
    /// UTF-16 offsets of `prefix`, to replace it with a completion.
    public let prefixRange: Range<Int>

    /// - Parameter cursor: UTF-16 offset; clamped to the text.
    public init(text: String, cursor: Int, dialect: SQLDialect) {
        let units = Array(text.utf16)
        let cursor = min(max(cursor, 0), units.count)
        let extents = SQLSplitter.extents(in: units, dialect: dialect)
        // An unterminated statement still owns the whitespace after it.
        let extent = extents.last { $0.range.lowerBound <= cursor && (cursor < $0.end || $0.end == $0.range.upperBound) }
        let start = extent?.range.lowerBound ?? cursor
        let tokens = extent.map { SQLLexer.tokenize(units.text(in: $0.range), dialect: dialect) } ?? []
        let relative = cursor - start

        let current = tokens.first { $0.range.lowerBound < relative && relative <= $0.range.upperBound }
        let isInside = current.map { relative < $0.range.upperBound || $0.defect == .unterminated } ?? false
        var prefixStart = relative
        var isLiteral = false
        var path: [String] = []
        switch current?.kind {
        case .word, .variable: prefixStart = current?.range.lowerBound ?? relative
        case .quotedIdentifier where isInside:
            prefixStart = current?.range.lowerBound ?? relative
            path = current.map { Self.path(in: $0, before: relative, dialect: dialect) } ?? []
        case .string, .bitString, .blockComment, .executableComment: isLiteral = isInside
        case .lineComment: isLiteral = true
        default: break
        }

        var walker = QueryWalker(tokens: tokens.filter { !$0.isTrivia }, cursor: relative, prefixStart: prefixStart, dialect: dialect)
        let result = walker.walk()
        clause = isLiteral ? .literal : result.clause
        tables = result.tables
        commonTableExpressions = result.commonTableExpressions
        qualifier = Self.qualifier(before: prefixStart, in: tokens, dialect: dialect) + path
        // Of a path between quotes, only what is after its last dot.
        if !path.isEmpty { prefixStart = (units[start..<cursor].lastIndex(of: .dot) ?? cursor) + 1 - start }
        prefixRange = start + prefixStart..<cursor
        prefix = path.isEmpty ? units.text(in: prefixRange).trimmingQuote() : units.text(in: prefixRange)
    }

    private static func qualifier(before position: Int, in tokens: [SQLToken], dialect: SQLDialect) -> [String] {
        var names: [String] = []
        var end = position
        var index = (tokens.lastIndex { $0.range.upperBound == end }) ?? -1
        while index >= 1, tokens[index].isSymbol("."), tokens[index].range.upperBound == end,
              var name = tokens[index - 1].name(in: dialect) {
            index -= 1
            let last = index
            while dialect.has(.pathsInNames), let start = DashedName.start(before: index, in: tokens) { index = start }
            if index < last { name = tokens[index..<last].map(\.text).joined() + name }
            names.insert(contentsOf: name.path(in: tokens[index], dialect), at: 0)
            end = tokens[index].range.lowerBound
            index -= 1
        }
        return names
    }

    /// The parts of a path between quotes that are complete before the cursor.
    private static func path(in token: SQLToken, before cursor: Int, dialect: SQLDialect) -> [String] {
        guard dialect.has(.pathsInNames) else { return [] }
        let written = String(decoding: Array(token.text.utf16).prefix(cursor - token.range.lowerBound), as: UTF16.self).trimmingQuote()
        return written.split(separator: ".", omittingEmptySubsequences: false).dropLast().map(String.init)
    }
}

private extension String {
    func trimmingQuote() -> String { utf8.first.map { [0x22, 0x60, 0x5B].contains($0) } == true ? String(dropFirst()) : self }

    /// A name between quotes can be a whole path.
    func path(in token: SQLToken, _ dialect: SQLDialect) -> [String] {
        guard dialect.has(.pathsInNames), token.kind == .quotedIdentifier else { return [self] }
        return split(separator: ".").map(String.init)
    }
}

/// `my-project-2`, which is several tokens.
private enum DashedName {
    /// Where the pieces glued before `index` start: a word and a dash.
    static func start(before index: Int, in tokens: [SQLToken]) -> Int? {
        guard index >= 2, isDash(tokens[index - 1], between: tokens[index - 2], and: tokens[index]) else { return nil }
        return index - 2
    }

    static func isDash(_ dash: SQLToken, between first: SQLToken, and second: SQLToken) -> Bool {
        dash.isSymbol("-") && isPart(first) && isPart(second) && first.range.upperBound == dash.range.lowerBound && dash.range.upperBound == second.range.lowerBound
    }

    private static func isPart(_ token: SQLToken) -> Bool { token.kind == .word || token.kind == .number }
}

/// Walks a statement once, keeping one frame per open parenthesis and one query per `SELECT` level.
private struct QueryWalker {
    struct Query {
        var parent: Int?
        var verb = ""
        var tables: [SQLContext.Table] = []
        var commonTableExpressions: [String] = []
    }

    struct Frame {
        var query: Int
        var clause: SQLContext.Clause
        /// False for the parentheses of an expression or a list.
        var isQuery: Bool
        var expectsTable = false
        /// After `WITH`, until the main statement.
        var isInWith = false
    }

    let tokens: [SQLToken]
    let cursor: Int
    let prefixStart: Int
    let dialect: SQLDialect

    private var queries = [Query()]
    private var frames = [Frame(query: 0, clause: .statement, isQuery: true)]
    private var index = 0

    init(tokens: [SQLToken], cursor: Int, prefixStart: Int, dialect: SQLDialect) {
        self.tokens = tokens
        self.cursor = cursor
        self.prefixStart = prefixStart
        self.dialect = dialect
    }

    mutating func walk() -> (clause: SQLContext.Clause, tables: [SQLContext.Table], commonTableExpressions: [String]) {
        var found: (query: Int, clause: SQLContext.Clause)?
        while index < tokens.count {
            if found == nil, tokens[index].range.lowerBound >= prefixStart { found = (frame.query, frame.clause) }
            step()
        }
        let (query, clause) = found ?? (frame.query, frame.clause)
        var tables: [SQLContext.Table] = []
        var names: [String] = []
        var next: Int? = query
        while let current = next {
            tables += queries[current].tables
            names += queries[current].commonTableExpressions
            next = queries[current].parent
        }
        return (clause, tables, names)
    }

    private var frame: Frame {
        get { frames[frames.count - 1] }
        set { frames[frames.count - 1] = newValue }
    }

    private func token(_ offset: Int) -> SQLToken? { tokens.indices.contains(index + offset) ? tokens[index + offset] : nil }

    /// A name glued to a dot is never a keyword: `u.from`.
    private var isQualified: Bool {
        guard let previous = token(-1) else { return false }
        return previous.isSymbol(".") && previous.range.upperBound == tokens[index].range.lowerBound
    }

    private mutating func step() {
        let token = tokens[index]
        if token.isSymbol("(") {
            open()
        } else if token.isSymbol(")") {
            if frames.count > 1 { frames.removeLast() }
            index += 1
            if frame.clause == .from { derivedTable() }
            return
        } else if token.isSymbol(",") {
            if frame.clause == .from { frame.expectsTable = true }
        } else if frame.isInWith, let name = token.name(in: dialect), definesCommonTable() {
            queries[frame.query].commonTableExpressions.append(name)
        } else if let word = token.keyword, !isQualified, keyword(word) {
            // The keyword changed the state.
        } else if frame.expectsTable, token.name(in: dialect) != nil {
            table()
            return
        }
        index += 1
    }

    private func definesCommonTable() -> Bool {
        let isFirst = token(-1)?.keyword == "WITH" || token(-1)?.keyword == "RECURSIVE" || token(-1)?.isSymbol(",") == true
        return isFirst && tokens[index].keyword != "RECURSIVE" && (token(1)?.keyword == "AS" || token(1)?.isSymbol("(") == true)
    }

    private mutating func open() {
        switch token(1)?.keyword {
        case "SELECT", "WITH", "VALUES", "TABLE":
            queries.append(Query(parent: frame.query))
            frame.expectsTable = false
            frames.append(Frame(query: queries.count - 1, clause: .statement, isQuery: true))
        default:
            var inner = frame
            inner.isQuery = false
            inner.isInWith = false
            if inner.clause == .tableName { inner.clause = queries[frame.query].verb == "INSERT" ? .insertColumns : .other }
            // `FROM (a JOIN b …)` lists tables; `FROM f(x)` has arguments.
            if inner.clause == .from, !inner.expectsTable { inner.clause = .other }
            frame.expectsTable = false
            frames.append(inner)
        }
    }

    /// Returns false when the word means nothing here.
    private mutating func keyword(_ word: String) -> Bool {
        let previous = token(-1)?.keyword
        func enter(_ clause: SQLContext.Clause, expectsTable: Bool = false) {
            frames[frames.count - 1].clause = clause
            frames[frames.count - 1].expectsTable = expectsTable
        }
        let isStart = frame.clause == .statement || frame.isInWith
        if isStart, frame.isQuery, queries[frame.query].verb.isEmpty || frame.isInWith { queries[frame.query].verb = word }
        switch word {
        case "WITH" where isStart:
            frame.isInWith = true
            enter(.other)
        case "SELECT":
            frame.isInWith = false
            enter(.select)
        case _ where token(-1)?.isSymbol("|>") == true && Self.columnPipes.contains(word): enter(.select)
        case "UNION", "INTERSECT", "EXCEPT":
            // `SELECT * EXCEPT (a)`
            guard frame.isQuery, token(-1)?.isSymbol("*") != true || !dialect.has(.pipes) else { return false }
            queries.append(Query(parent: queries[frame.query].parent, commonTableExpressions: queries[frame.query].commonTableExpressions))
            frame.query = queries.count - 1
            enter(.statement)
        case "ALL" where frame.clause == .statement: break
        case "FROM":
            // `EXTRACT(year FROM x)` and `IS DISTINCT FROM` have no tables.
            guard frame.isQuery, previous != "DISTINCT" else { return false }
            frame.isInWith = false
            enter(.from, expectsTable: true)
        case "JOIN", "STRAIGHT_JOIN": enter(.from, expectsTable: true)
        case "USING":
            let listsTables = queries[frame.query].verb == "DELETE" || queries[frame.query].verb == "MERGE"
            enter(listsTables ? .from : .on, expectsTable: listsTables)
        case "ON" where frame.clause == .from: enter(.on)
        case "WHERE": enter(.where)
        case "GROUP" where token(1)?.keyword == "BY": enter(.groupBy)
        case "ORDER" where token(1)?.keyword == "BY": if frame.isQuery { enter(.orderBy) }
        case "BY": break
        case "HAVING", "QUALIFY": enter(.having)
        case "LIMIT", "OFFSET", "FETCH": enter(.limit)
        case "RETURNING": enter(.returning)
        case "VALUES": enter(.values)
        case "SET": enter(.set)
        case "INSERT", "DELETE", "MERGE", "REPLACE":
            guard isStart else { return false }
            if word == "REPLACE" { queries[frame.query].verb = "INSERT" }
            frame.isInWith = false
            enter(.other)
        case "INTO": enter(.tableName, expectsTable: true)
        case "UPDATE":
            if previous == "KEY" || previous == "DO" {
                enter(.set)
            } else {
                frame.isInWith = false
                enter(isStart ? .tableName : .other, expectsTable: isStart)
            }
        case "TABLE", "TRUNCATE", "DESCRIBE", "VIEW": enter(.tableName, expectsTable: true)
        case "ONLY", "LATERAL", "IF", "NOT", "EXISTS", "IGNORE": return frame.expectsTable
        default:
            // Any other first word is a statement this helper does not follow.
            guard frame.clause == .statement else { return false }
            enter(.other)
        }
        return true
    }

    /// Reads `[[catalog.]schema.]name [[AS] alias]` at the current token.
    private mutating func table() {
        frame.expectsTable = false
        var parts: [String] = []
        var isUnderCursor = false
        while let part = token(0), var name = part.name(in: dialect) {
            isUnderCursor = part.range.lowerBound < cursor && cursor <= part.range.upperBound
            while dialect.has(.pathsInNames), let dash = token(1), let next = token(2), let last = token(0), DashedName.isDash(dash, between: last, and: next) {
                name += dash.text + next.text
                index += 2
            }
            parts += name.path(in: part, dialect)
            index += 1
            guard let dot = token(0), dot.isSymbol("."), let next = token(1), next.range.lowerBound == dot.range.upperBound else { break }
            index += 1
        }
        guard let name = parts.last, token(0)?.isSymbol(".") != true, !isUnderCursor else { return }
        // `FROM f(x)` calls a function; `INSERT INTO t (a)` lists columns.
        if frame.clause == .from, token(0)?.isSymbol("(") == true { return }
        let alias = alias()
        queries[frame.query].tables.append(.init(catalog: parts.dropLast(2).last, schema: parts.dropLast().last, name: name, alias: alias, isDerived: false))
    }

    /// The alias after `)` in a `FROM` list.
    private mutating func derivedTable() {
        guard let alias = alias() else { return }
        queries[frame.query].tables.append(.init(catalog: nil, schema: nil, name: alias, alias: nil, isDerived: true))
    }

    private mutating func alias() -> String? {
        if token(0)?.keyword == "AS" { index += 1 }
        // `FROM t INDEXED BY i`
        guard token(0)?.keyword != "INDEXED" || token(1)?.keyword != "BY" else { return nil }
        guard let token = token(0), let name = token.name(in: dialect), !Self.neverAlias.contains(token.keyword ?? "") else { return nil }
        index += 1
        return name
    }

    /// The operators of the pipe syntax that take columns, without the ones that mean the same in a query.
    private static let columnPipes: Set<String> = ["AGGREGATE", "EXTEND", "DROP", "RENAME", "PIVOT", "UNPIVOT", "WINDOW", "DISTINCT"]

    /// Keywords that may follow a table.
    private static let neverAlias: Set<String> = [
        "ADD", "ALTER", "CASCADE", "CROSS", "DEFAULT", "DROP", "EXCEPT", "FETCH", "FOR", "FORCE", "FULL", "GROUP", "HAVING", "IGNORE",
        "INNER", "INTERSECT", "INTO", "JOIN", "LEFT", "LIMIT", "NATURAL", "NOT", "OFFSET", "ON", "ORDER", "PARTITION", "PIVOT", "QUALIFY", "RENAME",
        "RESTRICT", "RETURNING", "RIGHT", "SELECT", "SET", "STRAIGHT_JOIN", "TABLESAMPLE", "UNION", "UNPIVOT", "USE", "USING", "VALUES", "WHERE",
        "WINDOW", "WITH",
    ]
}
