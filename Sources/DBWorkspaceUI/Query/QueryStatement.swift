import DBCore
import DBLanguage
import DBPolicy
import Foundation

/// A statement of the editor that is about to run.
struct QueryStatement: Sendable, Hashable {
    let text: String
    /// UTF-16 offset in the editor.
    let offset: Int

    static func split(_ text: String, language: QueryLanguage) -> [QueryStatement] {
        StatementSplitter.split(text, language: language).map { QueryStatement(text: $0.text, offset: $0.range.lowerBound) }
    }

    /// The statements in a part of the text: a selection, or exactly one of them.
    ///
    /// They end where they do in the whole text, because a `DELIMITER` of MySQL can come before the part.
    static func split(_ text: String, in range: Range<Int>, language: QueryLanguage) -> [QueryStatement] {
        let units = Array(text.utf16)
        func alone(_ part: Range<Int>) -> [QueryStatement] {
            split(String(decoding: units[part], as: UTF16.self), language: language).map { QueryStatement(text: $0.text, offset: $0.offset + part.lowerBound) }
        }
        let range = range.clamped(to: units.indices)
        let found = split(text, language: language).map { (statement: $0, range: $0.offset..<$0.offset + $0.text.utf16.count) }.filter { $0.range.overlaps(range) }
        let whole = found.filter { $0.range.clamped(to: range) == $0.range }
        // A piece from the inside of a statement or of a comment has its own semicolons.
        guard found.count > 1 || !whole.isEmpty else { return alone(range) }
        return found.flatMap { $0.range.clamped(to: range) == $0.range ? [$0.statement] : alone($0.range.clamped(to: range)) }
    }

    /// A name for its result: `SELECT users`, or how the text starts.
    func title(language: QueryLanguage) -> String {
        if let dialect = language.sqlDialect, let verb = Self.keywords(of: text, dialect: dialect).first {
            let table = SQLContext(text: text, cursor: 0, dialect: dialect).tables.first { !$0.isDerived }
            return [verb, table?.name].compactMap(\.self).joined(separator: " ").shortened(to: 60)
        }
        return text.shortened(to: 60)
    }

    /// The first words of a statement in uppercase, without comments. Only the start of the text is read.
    static func keywords(of text: String, dialect: SQLDialect) -> [String] {
        SQLLexer.tokenize(String(text.prefix(4_000)), dialect: dialect).lazy.filter { !$0.isTrivia }.prefix(5).map { $0.keyword ?? "" }
    }

    /// The only table that it reads, as the name for an exported `INSERT`.
    func onlyTable(dialect: SQLDialect) -> ObjectRef? {
        let tables = SQLContext(text: text, cursor: 0, dialect: dialect).tables
        guard tables.count == 1, let table = tables.first, !table.isDerived else { return nil }
        return ObjectRef(schema: table.schema, name: table.name)
    }
}

extension String {
    var sentenceCased: String { prefix(1).uppercased() + dropFirst() }

    /// The start of a text in one line.
    func shortened(to count: Int) -> String {
        let line = prefix(count * 4).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > count ? "\(line.prefix(count - 1))…" : line
    }
}

/// What a statement does with the transaction of its session. The session does not say it, so this follows the words of the user.
enum TransactionStep: Equatable {
    case begins, ends

    init?(_ statement: String, language: QueryLanguage) {
        guard let dialect = language.sqlDialect else { return nil }
        let words = QueryStatement.keywords(of: statement, dialect: dialect)
        switch words.first {
        case "BEGIN" where Self.startsTransaction(words, in: dialect): self = .begins
        case "START" where words.dropFirst().first == "TRANSACTION": self = .begins
        case "COMMIT", "END", "ABORT", "ROLLBACK":
            // `ROLLBACK TO` goes back to a savepoint, `AND CHAIN` starts another transaction and `PREPARED` is about a different one.
            guard !words.contains("TO"), !words.contains("CHAIN") || words.contains("NO"), !words.contains("PREPARED") else { return nil }
            self = .ends
        default: return nil
        }
    }

    private static func startsTransaction(_ begin: [String], in dialect: SQLDialect) -> Bool {
        switch dialect {
        case .postgres, .mysql, .sqlite: true
        // Followed by anything else, it is the start of a block of a script.
        case .bigquery: begin.count == 1 || begin[1] == "TRANSACTION"
        }
    }
}

/// The statements of a run after the rules of the connection (QRY-5).
struct CheckedRun: Sendable {
    let statements: [QueryStatement]
    let kinds: [StatementKind]
    let gate: SafeModeGate
    /// The ones that the gate asks about or refuses.
    let concerned: [QueryStatement]
    let mode: SafeMode
    /// A text that this app already knows that no server would run.
    let mistake: Mistake?

    struct Mistake: Sendable {
        let statement: QueryStatement
        let message: String
        /// UTF-16 offset in the statement.
        let position: Int?
    }

    /// Each statement is judged alone, because it also runs alone. A long script takes a while, so not on the main thread.
    /// - Parameter canEndTransaction: the session has a transaction from before the connection became read-only.
    @concurrent
    static func check(_ statements: [QueryStatement], engine: Engine, mode: SafeMode, canEndTransaction: Bool = false) async -> CheckedRun {
        var kinds: [StatementKind] = []
        var mistake: Mistake?
        var asked: (reasons: [String], statements: [QueryStatement]) = ([], []), refused = asked
        for statement in statements {
            let assessment = StatementPolicy.assess(statement.text, engine: engine)
            kinds.append(assessment.kind)
            if mistake == nil, case .syntax(let message, let position)? = assessment.syntaxError { mistake = Mistake(statement: statement, message: message, position: position) }
            var gate = SafeModeGate.decision(for: assessment, mode: mode)
            if case .refused = gate, canEndTransaction, statements.count == 1, TransactionStep(statement.text, language: QueryLanguage(engine: engine)) == .ends {
                gate = .needsConfirmation(["This connection is read-only now. This ends the transaction that was open before."])
            }
            switch gate {
            case .allowed: break
            case .needsConfirmation(let reasons):
                asked.reasons += reasons.filter { !asked.reasons.contains($0) }
                asked.statements.append(statement)
            case .refused(let reasons):
                refused.reasons += reasons.filter { !refused.reasons.contains($0) }
                refused.statements.append(statement)
            }
        }
        let gate: SafeModeGate = !refused.statements.isEmpty ? .refused(refused.reasons) : !asked.statements.isEmpty ? .needsConfirmation(asked.reasons) : .allowed
        return CheckedRun(statements: statements, kinds: kinds, gate: gate, concerned: refused.statements.isEmpty ? asked.statements : refused.statements, mode: mode, mistake: mistake)
    }
}
