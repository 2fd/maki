/// `VECTOR_SEARCH` of BigQuery. When the table makes its own vectors, BigQuery sends what is not a vector yet to a model: a text in `query_value`,
/// or a whole column of the other table (BQ-4). The text does not tell which tables do that, but it does tell when there is nothing to send.
public enum VectorSearch {
    /// The arguments that only say where and how to search. The names of the rest can bring a text.
    private static let harmlessNames: Set = ["base_table", "column_to_search", "top_k", "distance_type", "options"]

    /// Where the parentheses of the calls that look for a list of numbers open: `(TABLE t, 'vector', query_value => [0.1, -2])`. Whoever asks knows the
    /// name of the function.
    /// - Parameter tokens: without spaces nor comments.
    public static func numericCalls(in tokens: [SQLToken]) -> Set<Int> {
        // One pass, however many calls are inside of each other.
        var found: Set<Int> = [], calls: [Call] = []
        for (index, token) in tokens.enumerated() where token.kind == .punctuation {
            if token.isSymbol("(") || token.isSymbol("[") {
                calls.append(Call(open: index, tokens))
            } else if token.isSymbol(",") {
                guard !calls.isEmpty else { continue }
                calls[calls.count - 1].endArgument(at: index, tokens)
            } else if token.isSymbol(")") || token.isSymbol("]") {
                guard var call = calls.popLast() else { return found }
                call.endArgument(at: index, tokens)
                if tokens[call.open].isSymbol("("), token.isSymbol(")"), call.isNumeric { found.insert(call.open) }
            }
        }
        return found
    }

    private struct Call {
        let open: Int
        private var start: Int
        private var unnamed: Int
        private var values = 0
        private var isUnknown = false

        /// The table and its column can come without a name. The third one is the other table.
        var isNumeric: Bool { values == 1 && unnamed <= 2 && !isUnknown }

        init(open: Int, _ tokens: [SQLToken]) {
            (self.open, start) = (open, open + 1)
            // `FROM t |> CALL f(…)` gives it the first one.
            unnamed = open > 1 && tokens[open - 2].keyword == "CALL" ? 1 : 0
        }

        mutating func endArgument(at end: Int, _ tokens: [SQLToken]) {
            defer { start = end + 1 }
            guard end > start + 1, tokens[start + 1].isSymbol("=>") else { return unnamed += 1 }
            let name = tokens[start].keyword?.lowercased() ?? ""
            if name == "query_value" {
                values += 1
                if !VectorSearch.isListOfNumbers(tokens[(start + 2)..<end]) { isUnknown = true }
            } else if !harmlessNames.contains(name) {
                isUnknown = true
            }
        }
    }

    /// `[0.1, -2]` and `ARRAY<FLOAT64>[0.1, -2]`. It ends at the first thing that is not a number.
    private static func isListOfNumbers(_ tokens: ArraySlice<SQLToken>) -> Bool {
        var tokens = tokens
        if tokens.first?.keyword == "ARRAY" {
            tokens = tokens.dropFirst()
            if tokens.first?.isSymbol("<") == true {
                guard tokens.count > 3, ["FLOAT64", "FLOAT32"].contains(tokens[tokens.startIndex + 1].keyword), tokens[tokens.startIndex + 2].isSymbol(">") else { return false }
                tokens = tokens.dropFirst(3)
            }
        }
        guard tokens.count > 2, tokens.first?.isSymbol("[") == true, tokens.last?.isSymbol("]") == true else { return false }
        var isNumberNext = true
        for token in tokens.dropFirst().dropLast() {
            if isNumberNext, token.isSymbol("-") || token.isSymbol("+") { continue }
            guard isNumberNext ? token.kind == .number && token.defect == nil : token.isSymbol(",") else { return false }
            isNumberNext.toggle()
        }
        return !isNumberNext
    }
}
