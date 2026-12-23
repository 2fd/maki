import DBLanguage
import Testing

/// Which calls only compare numbers, so that BigQuery has nothing to send to a model (BQ-4).
@Suite struct VectorSearchTests {
    /// The text of each call that passes, from its parenthesis on.
    private func numeric(_ text: String) -> [String] {
        let tokens = SQLLexer.tokenize(text, dialect: .bigquery).filter { !$0.isTrivia }
        return VectorSearch.numericCalls(in: tokens).sorted().map { String(text.dropFirst(tokens[$0].range.lowerBound)) }
    }

    @Test(arguments: [
        "(TABLE d.t, 'v', query_value => [0.1, -2, +3, 1e-5])", "(TABLE d.t, 'v', query_value => ARRAY<FLOAT64>[1])", "(TABLE d.t, 'v', QUERY_VALUE => ARRAY[1, 2], TOP_K => 5)",
        "(base_table => TABLE d.t, column_to_search => 'v', query_value=>[.5], distance_type => 'COSINE', options => '{\"use_brute_force\":true}')",
        "('v', query_value /* a */ => [ 1 -- b\n ])", "((SELECT * FROM d.t WHERE a IN (1, 2)), 'v', query_value => [1.5])",
    ])
    func numbers(_ call: String) { #expect(numeric("SELECT * FROM VECTOR_SEARCH" + call) == [call]) }

    @Test(arguments: [
        "(TABLE d.t, 'v', query_value => 'text')", "(TABLE d.t, 'v', query_value => ['text'])", "(TABLE d.t, 'v', query_value => [1, 'text'])", "(TABLE d.t, 'v', query_value => [1, a])",
        "(TABLE d.t, 'v', query_value => (SELECT [1.0]))", "(TABLE d.t, 'v', query_value => @v)", "(TABLE d.t, 'v', query_value => [1.0] || f('text'))", "(TABLE d.t, 'v', query_value => [])",
        "(TABLE d.t, 'v', query_value => [1,])", "(TABLE d.t, 'v', query_value => ARRAY<STRING>[1])", "(TABLE d.t, 'v', query_value => ARRAY(SELECT 1.0))", "(TABLE d.t, 'v', query_value => CAST([1] AS STRING))",
        "(TABLE d.t, 'v', TABLE d.q)", "(TABLE d.t, 'v', (SELECT 1))", "(TABLE d.t, 'v', TABLE d.q, query_value => [1])", "(TABLE d.t, 'v', query_table => TABLE d.q, query_value => [1])",
        "(TABLE d.t, 'v', query_value => [1], query_value => 'text')", "(TABLE d.t, 'v', query_value => [1], query_column_to_search => 'notes')", "(TABLE d.t, 'v', `query_value` => [1])",
        "(TABLE d.t, 'v')", "()", "(query_value =>)", "(TABLE d.t, 'v', query_value => [1]", "(TABLE d.t, 'v', query_value => [1)]", "[1, 2]", "(TABLE d.t, 'v', query_value => [1 2])",
    ])
    func anythingElse(_ call: String) { #expect(numeric("SELECT * FROM VECTOR_SEARCH" + call) == []) }

    /// There the table comes before the call.
    @Test func aPipeGivesTheFirstTable() {
        #expect(numeric("FROM d.t |> CALL VECTOR_SEARCH('v', query_value => [1])").count == 1)
        #expect(numeric("FROM d.t |> CALL VECTOR_SEARCH('v', TABLE d.q, query_value => [1])") == [])
    }

    @Test func eachCallIsLookedAtByItself() {
        #expect(numeric("SELECT f((SELECT * FROM g(query_value => [1])), query_value => 'a'), h(query_value => [2])") == ["(query_value => [1])), query_value => 'a'), h(query_value => [2])", "(query_value => [2])"])
    }

    @Test(.timeLimit(.minutes(1))) func hostileNestingTakesOnePass() {
        let depth = 100_000
        #expect(numeric(String(repeating: "f(query_value => [1, ", count: depth)) == [])
        #expect(numeric(String(repeating: "f(", count: depth) + "query_value => [1]" + String(repeating: ")", count: depth)).count == 1)
    }
}
