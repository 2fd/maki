import DBCore
import DBLanguage

// What only BigQuery has: the pipe syntax, and functions with a path.

extension SQLAnalyzer {
    /// The operators that only read. GoogleSQL also has some that write, such as `|> INSERT` and `|> EXPORT DATA`.
    /// https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/pipe-syntax
    private static let pipes = words("""
        AGGREGATE AS CALL CROSS DISTINCT DROP EXCEPT EXTEND FULL INNER INTERSECT JOIN LEFT LIMIT MATCH_RECOGNIZE NATURAL ORDER PIVOT RENAME RIGHT SELECT SET
        TABLESAMPLE UNION UNPIVOT WHERE WINDOW WITH
        """)

    mutating func checkPipe(at index: Int) {
        guard let word = keyword(index + 1), Self.pipes.contains(word) else {
            let name = tokens.indices.contains(index + 1) ? printable(tokens[index + 1].text) : ""
            return result.refuseEffect("“|> \(name)” is not an operator that is known to only read.", kind: .unknown)
        }
        // `|> WITH a AS (SELECT …)` has no query after it.
        if word == "WITH" { readCommonTables(at: index + 1, isInPipe: true) }
    }

    /// `WITH RECURSIVE a AS (…) WITH DEPTH [AS b] [BETWEEN 1 AND 5 | MAX 5]`. False when it is not well formed.
    func skipDepthClause(_ index: inout Int) -> Bool {
        guard dialect.has(.withExpressions), keyword(index) == "WITH", keyword(index + 1) == "DEPTH" else { return true }
        func isLimit(_ index: Int) -> Bool { tokens.indices.contains(index) && [.number, .parameter].contains(tokens[index].kind) || keyword(index) == "UNBOUNDED" }
        index += 2
        if keyword(index) == "AS" {
            guard isName(index + 1) else { return false }
            index += 2
        }
        if keyword(index) == "BETWEEN" {
            guard isLimit(index + 1), keyword(index + 2) == "AND", isLimit(index + 3) else { return false }
            index += 4
        } else if keyword(index) == "MAX" {
            guard isLimit(index + 1) else { return false }
            index += 2
        }
        return true
    }

    // MARK: Functions

    /// `name(…)`, `NET.HOST(…)`, `` `project.dataset.name`(…) ``, and also `(value).name(…)` and `(value).(NET.HOST)(…)`. After `AS` there can be a
    /// call too, as in `WITH(a AS f(), a)`.
    mutating func checkPathFunction(at index: Int) {
        guard isName(index), isCalled(index), !declaredNames.contains(index) else { return }
        guard var path = functionPath(endingAt: index) else { return result.refuse("The name of a function could not be read.", kind: .unknown) }
        let shown = path.joined(separator: "."), catalog = dialect.functions
        path = path.map(\.lowercasedASCII)
        // `SAFE.` turns the errors of any function into NULL.
        if path.count > 1, path[0] == "safe" { path.removeFirst() }
        if catalog.safe.contains(path.joined(separator: ".")) { return }
        if path == ["vector_search"], numericCalls.contains(index + 1) { return }
        if path.count <= 2, let effect = catalog.effect(of: path[path.count - 1], schema: path.dropLast().last) {
            return result.refuseEffect("\(printable(shown))() \(effect.message)", kind: effect.kind)
        }
        if path.count == 1, isSyntax(at: index) { return }
        result.noteUnknownFunction(shown)
    }

    private func isCalled(_ index: Int) -> Bool {
        if isSymbol("(", index + 1) { return true }
        guard isSymbol(")", index + 1), isSymbol("(", index + 2), let open = partner[index + 1] else { return false }
        return isSymbol(".", open - 1)
    }

    /// `project.dataset.name` and `SAFE.NET.HOST` have three parts. More than these are of a text that wants to keep this app busy.
    private static let longestPath = 8

    /// `nil` for a name that nobody can read.
    private func functionPath(endingAt last: Int) -> [String]? {
        var path: [String] = [], index = last
        while path.count <= Self.longestPath {
            guard let name = tokens[index].name(in: dialect), !name.isEmpty else { return nil }
            path.insert(contentsOf: tokens[index].kind == .quotedIdentifier ? name.split(separator: ".", omittingEmptySubsequences: false).map(String.init) : [name], at: 0)
            guard isSymbol(".", index - 1), isName(index - 2) else { return path }
            index -= 2
        }
        return nil
    }
}
