import DBCore
import DBLanguage

extension SQLAnalyzer {
    /// `WITH [RECURSIVE] name [(columns)] AS [[NOT] MATERIALIZED] (query) [SEARCH …] [CYCLE …], … query`.
    /// Only marks where the queries start; the scan reaches them later.
    /// - Parameter isInPipe: There is no query after the list.
    mutating func readCommonTables(at with: Int, isInPipe: Bool = false) {
        var index = with + 1
        if keyword(index) == "RECURSIVE", isName(index + 1), keyword(index + 1) != "AS" { index += 1 }
        while true {
            guard isName(index), keyword(index) != "WITH" else { return refuseCommonTables() }
            declaredNames.insert(index)
            index += 1
            if isSymbol("(", index) { index = end(ofGroupAt: index) }
            guard keyword(index) == "AS" else { return refuseCommonTables() }
            index += 1
            if keyword(index) == "NOT" { index += 1 }
            if keyword(index) == "MATERIALIZED" { index += 1 }
            guard isSymbol("(", index) else { return refuseCommonTables() }
            expectedQueries.insert(index + 1)
            index = end(ofGroupAt: index)
            guard skipSearchClause(&index), skipCycleClause(&index), skipDepthClause(&index) else { return refuseCommonTables() }
            guard isSymbol(",", index) else { break }
            index += 1
        }
        if isInPipe { return }
        guard index < tokens.count else { return refuseCommonTables() }
        expectedQueries.insert(index)
    }

    private mutating func refuseCommonTables() {
        result.refuse("The WITH clause could not be read.", kind: .unknown)
    }

    // MARK: SEARCH and CYCLE

    // They return false when the clause is not well formed. A column can be called `set`, so the names are read by their position:
    // looking for the word would find the wrong one, and the statement after the clause would not be checked.

    /// `SEARCH DEPTH FIRST BY a, b SET c`
    private func skipSearchClause(_ index: inout Int) -> Bool {
        guard dialect.has(.searchClause), keyword(index) == "SEARCH" else { return true }
        guard ["DEPTH", "BREADTH"].contains(keyword(index + 1)), keyword(index + 2) == "FIRST", keyword(index + 3) == "BY" else { return false }
        index += 4
        return skipNames(&index) && skipName(&index, after: "SET")
    }

    /// `CYCLE a, b SET c [TO 'x' DEFAULT 'y'] USING d`, and `CYCLE a, b RESTRICT` in MariaDB.
    private func skipCycleClause(_ index: inout Int) -> Bool {
        guard keyword(index) == "CYCLE" else { return true }
        index += 1
        guard skipNames(&index) else { return false }
        switch dialect {
        case .postgres: break
        case .mysql:
            index += 1
            return keyword(index - 1) == "RESTRICT"
        case .sqlite, .bigquery: return false
        }
        guard skipName(&index, after: "SET") else { return false }
        if keyword(index) == "TO" {
            // Between them there are only constants, which cannot contain these reserved words.
            guard skipConstant(&index, until: "DEFAULT"), skipConstant(&index, until: "USING") else { return false }
        }
        return skipName(&index, after: "USING")
    }

    private func skipNames(_ index: inout Int) -> Bool {
        while isName(index) {
            index += 1
            guard isSymbol(",", index) else { return true }
            index += 1
        }
        return false
    }

    private func skipName(_ index: inout Int, after word: String) -> Bool {
        guard keyword(index) == word, isName(index + 1) else { return false }
        index += 2
        return true
    }

    private func skipConstant(_ index: inout Int, until word: String) -> Bool {
        while index < tokens.count, !isSymbol("(", index), !isSymbol(")", index), keyword(index) != word { index += 1 }
        return keyword(index) == word
    }
}
