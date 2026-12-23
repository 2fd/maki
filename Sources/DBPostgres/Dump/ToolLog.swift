import Foundation

/// What `pg_dump --verbose` and `pg_restore --verbose` say while they work: where they are, warnings, and why they failed.
struct ToolLog {
    /// Object or phase in progress, for people.
    private(set) var current: String?
    /// Tables whose rows were copied, or are now.
    private(set) var tables = 0
    /// Tables and views created.
    private(set) var relations = 0

    private var lines = LineReader()
    /// Where a line without a label belongs: PostgreSQL writes the rest of a message like that.
    private var open = Section.none
    private var texts: [String] = []
    private var hiddenWarnings = 0
    private var failures: [String] = []
    private var entry: String?

    private enum Section { case none, warning, failure }

    private static let maximumWarnings = 50, maximumFailures = 12, maximumLength = 500
    private static let relationKinds: Set = ["TABLE", "VIEW", "MATERIALIZED VIEW", "FOREIGN TABLE"]

    mutating func add(_ data: Data) {
        var complete: [String] = []
        lines.add(data) { complete.append($0) }
        for line in complete { read(line) }
    }

    /// Call it when the tool ended.
    mutating func finish() {
        var last = ""
        lines.finish { last = $0 }
        read(last)
    }

    var warnings: [String] { hiddenWarnings == 0 ? texts : texts + ["There are \(hiddenWarnings) more warnings like these."] }

    /// Why it failed, in its own words. Never the statement that failed, which can have a password: the server says what is wrong with it.
    var failure: String? { failures.isEmpty ? nil : failures.joined(separator: "\n") }

    /// What `pg_restore` was doing when it failed, like `TABLE public users`.
    var failedEntry: String? { entry }

    // MARK: Lines

    private mutating func read(_ line: String) {
        guard let message = Self.message(in: line) else { return readContinuation(line) }
        open = .none
        if let text = message.after("warning: ") ?? message.after("WARNING: ") {
            addWarning(text)
        } else if let text = message.after("error: ") ?? message.after("fatal: ") {
            open = .failure
            addFailure(text)
        } else if let text = message.after("detail: ") ?? message.after("hint: ") {
            // Of whatever came before.
            guard !text.hasPrefix("Query was:"), !text.hasPrefix("Command was:") else { return }
            if !failures.isEmpty {
                addFailure(text)
            } else if let last = texts.indices.last, hiddenWarnings == 0, texts[last].count < 2 * Self.maximumLength {
                texts[last] += " " + text.forDisplay(limit: Self.maximumLength)
            }
        } else if let text = message.after("from TOC entry ") {
            // “215; 1259 16385 TABLE public users ana”
            entry = text.split(separator: " ", maxSplits: 3).last?.forDisplay(limit: 200)
        } else if let name = message.after("dumping contents of table ") ?? message.after("processing data for table ") {
            // For SQL text, `pg_dump` says both.
            if line.hasPrefix("pg_restore: ") || message.hasPrefix("dumping") { tables += 1 }
            current = Self.unquoted(name)
        } else if let text = message.after("creating ") {
            guard let quote = text.firstIndex(of: "\"") else { return setPhase(message) }
            if Self.relationKinds.contains(text[..<quote].trimmingCharacters(in: .whitespaces)) { relations += 1 }
            current = "Creating \(text[..<quote].lowercased())\(Self.unquoted(text[quote...]))".forDisplay(limit: 200)
        } else if !message.hasPrefix("while ") {
            setPhase(message)
        }
    }

    private mutating func readContinuation(_ line: String) {
        // A notice of the server that the tool does not label.
        if let text = line.after("WARNING:") { return addWarning(text) }
        if ["NOTICE:", "INFO:", "LOG:", "DEBUG:", "HINT:", "DETAIL:"].contains(where: line.hasPrefix), open != .failure { return }
        guard open == .failure, !line.isEmpty else { return }
        // `LINE 1: …` quotes the statement too.
        if line.hasPrefix("Command was:") || line.hasPrefix("LINE ") { return open = .none }
        addFailure(line)
    }

    private mutating func addWarning(_ text: some StringProtocol) {
        open = .warning
        if texts.count < Self.maximumWarnings { texts.append(text.forDisplay(limit: Self.maximumLength)) } else { hiddenWarnings += 1 }
    }

    private mutating func addFailure(_ text: some StringProtocol) {
        guard failures.count < Self.maximumFailures else { return }
        failures.append(text.forDisplay(limit: Self.maximumLength))
    }

    /// “reading user-defined tables”
    private mutating func setPhase(_ text: Substring) {
        let text = text.forDisplay(limit: 200)
        guard let first = text.first else { return }
        current = first.uppercased() + text.dropFirst()
    }

    /// Without `pg_dump: `, nor the part of the program that old versions add, as in `pg_dump: [archiver] `.
    private static func message(in line: String) -> Substring? {
        guard let text = line.after("pg_dump: ") ?? line.after("pg_restore: ") else { return nil }
        guard text.first == "[", let end = text.range(of: "] ") else { return text }
        return text[end.upperBound...]
    }

    /// Names come in quotes, but the quotes that they have inside are not doubled.
    private static func unquoted(_ text: Substring) -> String {
        guard text.count >= 2, text.first == "\"", text.last == "\"" else { return text.forDisplay(limit: 200) }
        return text.dropFirst().dropLast().forDisplay(limit: 200)
    }
}

extension StringProtocol where SubSequence == Substring {
    /// What follows `prefix`, if the text starts with it.
    func after(_ prefix: String) -> Substring? { hasPrefix(prefix) ? dropFirst(prefix.count) : nil }
}
