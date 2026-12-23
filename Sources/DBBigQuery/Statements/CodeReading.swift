import DBCore
import DBLanguage

/// What a piece of GoogleSQL names, for looking at it before it runs: the statement itself, the query of a view, or the body of a function.
///
/// `DBPolicy` already refused what the text of a statement says. This is for what is behind the names, which only BigQuery knows, and that is
/// why the lists have too much rather than too little: a name that is no table is not found, and then nothing happens.
struct CodeReading: Sendable {
    /// Names that are where a table can be, with one to three parts.
    private(set) var tables: Set<[String]> = []
    /// Names that the text itself gives to something, in lowercase. A path that starts with one is most likely a column: `FROM orders AS o, o.items`.
    private(set) var aliases: Set<String> = []
    /// Functions that are not known to be of BigQuery.
    private(set) var routines: Set<[String]> = []
    /// Names that are where a table or a function can be, and do not have the parts of one, so nobody can look at them.
    private(set) var strangeNames: Set<[String]> = []
    /// What the functions of BigQuery that it calls do besides reading, each in a sentence without a subject: “calls AI.GENERATE(), which …”.
    private(set) var effects: [String] = []
    /// BigQuery could read the text in another way than this app.
    let isAmbiguous: Bool
    let isLegacySQL: Bool
    /// There is code after a semicolon.
    let isScript: Bool

    private let tokens: [SQLToken]

    init(_ text: String) {
        let all = SQLLexer.tokenize(text, dialect: .bigquery)
        isAmbiguous = all.contains { $0.defect != nil }
        // It is not known what BigQuery does with this line when the request says the opposite, so it is not sent.
        isLegacySQL = all.contains { $0.kind == .lineComment && $0.text.lowercased().drop { "#- \t".contains($0) }.hasPrefix("legacysql") }
        let tokens = all.filter { !$0.isTrivia }
        isScript = tokens.firstIndex { $0.isSymbol(";") }.map { end in tokens[end...].contains { !$0.isSymbol(";") } } ?? false
        self.tokens = tokens
        readFunctions(except: readTables())
        if tokens.first?.keyword == "GRAPH" { note("uses a graph query, which this app does not check") }
        // Scripts have labels. In a query it can only be of a project with a domain, whose name Google wants in quotes.
        if !isScript, tokens.contains(where: { $0.isSymbol(":") }) { note("has a “:” outside of quotes, which this app does not check") }
    }

    // MARK: Paths

    private struct Path {
        var parts: [String]
        /// The first part has dashes, which in an expression are subtractions: `a-b.f(x)`.
        var afterDash: String?
        /// Index of the token after it.
        var end: Int
    }

    private func isName(_ index: Int) -> Bool { tokens.indices.contains(index) && (tokens[index].kind == .word || tokens[index].kind == .quotedIdentifier) }
    private func isSymbol(_ symbol: String, _ index: Int) -> Bool { tokens.indices.contains(index) && tokens[index].isSymbol(symbol) }
    private func keyword(_ index: Int) -> String? { tokens.indices.contains(index) ? tokens[index].keyword : nil }
    private func touches(_ index: Int) -> Bool { index > 0 && index < tokens.count && tokens[index - 1].range.upperBound == tokens[index].range.lowerBound }

    /// `` my-project.sales.orders `` and `` `my-project.sales`.orders ``
    private func path(at start: Int) -> Path? {
        guard isName(start) else { return nil }
        var path = Path(parts: [], end: start), index = start
        while isName(index) {
            let token = tokens[index]
            if token.kind == .quotedIdentifier {
                path.parts += (token.name(in: .bigquery) ?? "").split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            } else {
                path.parts.append(token.text)
            }
            index += 1
            if path.parts.count == 1, token.kind == .word {
                while isSymbol("-", index), touches(index), touches(index + 1), tokens[index + 1].kind == .word || tokens[index + 1].kind == .number {
                    path.afterDash = tokens[index + 1].text
                    path.parts[0] += "-" + tokens[index + 1].text
                    index += 2
                }
            }
            path.end = index
            guard isSymbol(".", index) else { break }
            index += 1
        }
        return path
    }

    /// The project, the dataset and the name, or only the last ones. `nil` for a name with other parts.
    private static func normalized(_ parts: [String]) -> [String]? {
        guard let end = parts.lastIndex(where: { $0.contains(":") }) else { return parts.count <= 3 ? parts : nil }
        // The project has a domain, with its dots: `example.com:old`.
        let parts = [parts[...end].joined(separator: ".")] + parts[(end + 1)...]
        return parts.count == 3 ? parts : nil
    }
    private static func isSystemView(_ parts: [String]) -> Bool { parts.count >= 4 && parts[parts.count - 2].uppercased() == "INFORMATION_SCHEMA" }

    // MARK: Tables

    private static let endsOfFrom: Set = ["WHERE", "GROUP", "HAVING", "QUALIFY", "WINDOW", "ORDER", "LIMIT", "SELECT", "UNION", "INTERSECT", "EXCEPT", "SET", "WHEN", "VALUES"]
    private static let startsOfTable: Set = ["FROM", "JOIN", "TABLE", "USING", "INSERT", "INTO", "UPDATE", "MERGE"]
    /// The name after these is never a function, even with a parenthesis: `INSERT INTO sales.orders (id)`.
    private static let startsOfTarget: Set = ["INSERT", "INTO", "UPDATE", "MERGE"]
    private static let notTables: Set = ["SELECT", "WITH", "FROM", "UNNEST", "LATERAL", "TABLE", "INTO", "FUNCTION", "VALUES"]

    /// - Returns: Where the names of the tables that it changes are.
    private mutating func readTables() -> Set<Int> {
        var targets: Set<Int> = []
        struct Level {
            /// What a comma separates here are tables.
            var isList: Bool
            /// `EXTRACT(YEAR FROM t.day)`
            var isExtraction = false
        }
        var levels = [Level(isList: false)], isExpected = false, index = 0
        while index < tokens.count {
            let token = tokens[index], word = token.keyword, top = levels.count - 1
            if token.isSymbol("(") {
                levels.append(Level(isList: isExpected, isExtraction: keyword(index - 1) == "EXTRACT"))
            } else if token.isSymbol(")") {
                if top > 0 { levels.removeLast() }
                isExpected = false
                addAlias(at: index + 1)
            } else if token.isSymbol(",") {
                isExpected = levels[top].isList
            } else if token.isSymbol("|>") || token.isSymbol(";") {
                (levels[top].isList, isExpected) = (false, false)
            } else if word == "AS" {
                isExpected = false
                addAlias(at: index + 1)
                // `WITH a AS (…)`: the name comes before.
                if isSymbol("(", index + 1) { addAlias(at: index - 1) }
            } else if let word, Self.startsOfTable.contains(word) {
                let isOther = (word == "FROM" && (levels[top].isExtraction || keyword(index - 1) == "DISTINCT")) || (["USING", "INSERT"].contains(word) && isSymbol("(", index + 1))
                isExpected = !isOther
                if isExpected, word == "FROM" || word == "JOIN" { levels[top].isList = true }
            } else if isExpected, word.map({ !Self.notTables.contains($0) }) ?? isName(index), let path = path(at: index) {
                // A function that gives a table is with the functions.
                let isTarget = keyword(index - 1).map(Self.startsOfTarget.contains) ?? false
                if isTarget { targets.insert(index) }
                if isTarget || !isSymbol("(", path.end) {
                    if let name = Self.normalized(path.parts) { tables.insert(name) } else if !Self.isSystemView(path.parts) { strangeNames.insert(path.parts) }
                    aliases.insert((path.parts.last ?? "").lowercased())
                    addAlias(at: path.end)
                }
                isExpected = false
                index = path.end
                continue
            } else {
                if let word, Self.endsOfFrom.contains(word) { levels[top].isList = false }
                isExpected = false
            }
            index += 1
        }
        return targets
    }

    private mutating func addAlias(at index: Int) {
        guard isName(index), let name = tokens[index].name(in: .bigquery)?.lowercased(), tokens[index].kind == .quotedIdentifier || !Self.ownWords.contains(name) else { return }
        aliases.insert(name)
    }

    // MARK: Functions

    private static let ownFunctions = Set(Vocabulary.functions(for: .sql(.bigquery)).map { $0.lowercased() })
    private static let ownWords = Set(Vocabulary.keywords(for: .sql(.bigquery)).map { $0.lowercased() })
    private static let namespaces: Set = ["ai", "aead", "bq", "d3a_count", "hll_count", "keys", "kll_quantiles", "ml", "net", "obj"]

    /// These calculate, or show what a trained model has. The others can send data to a model, and nothing limits what that costs.
    private static let harmlessModels = Set("""
        advanced_weights arima_coefficients arima_evaluate bag_of_words bucketize centroids confusion_matrix distance feature_cross feature_importance feature_info
        global_explain hash_bucketize imputer label_encoder lp_norm max_abs_scaler min_max_scaler multi_hot_encoder ngrams normalizer one_hot_encoder
        polynomial_expand principal_component_info principal_components quantile_bucketize robust_scaler roc_curve standard_scaler tf_idf training_info trial_info weights
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// These calculate. The others of `KEYS`, and any new one, can ask Cloud KMS with a key that the statement names.
    private static let localKeyFunctions: Set = ["add_key_from_raw_bytes", "keyset_from_json", "keyset_length", "keyset_to_json", "new_keyset", "rotate_keyset"]
    /// All that BigQuery has in these namespaces. A dataset can have the same name, so any other one can be of a user.
    private static let namespacedFunctions = Set("""
        aead.decrypt_bytes aead.decrypt_string aead.encrypt d3a_count.extract d3a_count.init d3a_count.merge d3a_count.merge_partial hll_count.extract hll_count.init
        hll_count.merge hll_count.merge_partial kll_quantiles.extract_float64 kll_quantiles.extract_int64 kll_quantiles.extract_point_float64
        kll_quantiles.extract_point_int64 kll_quantiles.init_float64 kll_quantiles.init_int64 kll_quantiles.merge_float64 kll_quantiles.merge_int64 kll_quantiles.merge_partial
        kll_quantiles.merge_point_float64 kll_quantiles.merge_point_int64 net.host net.ip_from_string net.ip_net_mask net.ip_to_string net.ip_trunc net.ipv4_from_int64 net.ipv4_to_int64
        net.public_suffix net.reg_domain net.safe_ip_from_string
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private mutating func readFunctions(except targets: Set<Int>) {
        var index = 0
        let numericSearches = VectorSearch.numericCalls(in: tokens)
        while index < tokens.count {
            guard let path = path(at: index) else { index += 1; continue }
            // `(value).(NET.HOST)(…)`
            let isChained = isSymbol(".", index - 2) && isSymbol("(", index - 1) && isSymbol(")", path.end) && isSymbol("(", path.end + 1)
            if isChained || (isSymbol("(", path.end) && !targets.contains(index)) {
                // The value before the point is an argument too, and nobody looks at that one.
                let isNumeric = !isChained && numericSearches.contains(path.end)
                addFunction(path.parts, isNumericSearch: isNumeric)
                if let last = path.afterDash { addFunction([last] + path.parts.dropFirst(), isNumericSearch: isNumeric) }
            }
            index = path.end
        }
    }

    /// - Parameter isNumericSearch: What it has between its parentheses is what a `VECTOR_SEARCH` with nothing for a model has.
    private mutating func addFunction(_ parts: [String], isNumericSearch: Bool) {
        var parts = parts
        if parts.count > 1, parts[0].lowercased() == "safe" { parts.removeFirst() }
        let names = parts.map { $0.lowercased() }, shown = "\(parts.joined(separator: ".").prefix(100))()"
        guard names.count > 1, Self.namespaces.contains(names[0]) else {
            switch names[0] {
            case _ where names.count > 1: addRoutine(parts)
            case "external_query": note("calls \(shown), which runs a query in another database")
            case "external_object_transform": note("calls \(shown), which makes links that open files for anybody")
            case "graph_table": note("calls \(shown), which this app does not check")
            case "dlp_key_chain": note("calls \(shown), \(Self.keyService)")
            case "st_regionstats": note("calls \(shown), which runs in Earth Engine and costs money that no limit covers")
            case "vector_search": if !isNumericSearch { note("calls \(shown) with more than a list of numbers, which can send data to a model and cost money that no limit covers") }
            case let name: if !Self.ownFunctions.contains(name), !Self.ownWords.contains(name) { addRoutine(parts) }
            }
            return
        }
        switch (names[0], names[1]) {
        case ("ai", _): note("calls \(shown), which sends data to a model and costs money that no limit covers")
        case ("ml", let name) where !Self.harmlessModels.contains(name): note("calls \(shown), which can send data to a model and cost money that no limit covers")
        case ("obj", let name) where name != "make_ref": note("calls \(shown), which can give access to files")
        case ("bq", _): note("calls \(shown), which manages BigQuery")
        case ("keys", let name) where !Self.localKeyFunctions.contains(name): note("calls \(shown), \(Self.keyService)")
        case ("aead", _), ("d3a_count", _), ("hll_count", _), ("kll_quantiles", _), ("net", _):
            if !Self.namespacedFunctions.contains(names.joined(separator: ".")) { addRoutine(parts) }
        default: break
        }
    }

    private static let keyService = "which asks the service of keys of Google and is charged apart"

    private mutating func addRoutine(_ parts: [String]) {
        if let name = Self.normalized(parts) { routines.insert(name) } else { strangeNames.insert(parts) }
    }

    private mutating func note(_ effect: String) {
        if effects.count < 5, !effects.contains(effect) { effects.append(effect) }
    }
}
