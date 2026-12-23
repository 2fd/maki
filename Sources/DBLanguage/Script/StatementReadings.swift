import DBCore

/// A statement as each server reads it.
///
/// MySQL and MariaDB run what a comment like `/*!80000 … */` has inside when their version is that one or later. The same text can so be
/// a `SET` for some servers and a `DROP DATABASE` for others, and nobody knows which one will get the file.
struct StatementReadings: Sendable, Hashable {
    private enum Product { case mysql, mariaDB, tiDB }

    private struct Reading: Sendable, Hashable {
        let product: Product
        /// As in `80036` for 8.0.36. All of them read the same.
        var versions = 0..<Int.max
        var outline: StatementOutline

        func runs(_ comment: VersionComment) -> Bool {
            switch (comment.audience, product) {
            case (.mysqlAndMariaDB, .tiDB), (.tiDB, .tiDB): true
            case (.mysqlAndMariaDB, .mysql), (.mysqlAndMariaDB, .mariaDB), (.mariaDB, .mariaDB): isCode(comment)
            default: false
            }
        }

        private func isCode(_ comment: VersionComment) -> Bool {
            guard let version = comment.version else { return true }
            // Since 5.7, what is new in MySQL is different from what is new in MariaDB.
            let isOnlyForMySQL = comment.audience == .mysqlAndMariaDB && (50_700...99_999).contains(version)
            return version <= versions.lowerBound && !(product == .mariaDB && isOnlyForMySQL)
        }
    }

    /// With all the code that any server runs.
    private(set) var main = StatementOutline()
    /// One for each group of versions, once the statement has a comment that is code for some of them.
    private var others: [Reading] = []
    private var thresholds: Set<Int> = []
    private var isUnclear = false

    /// Statements of real dumps have two or three. Each one more takes the time of another reading.
    private static let maximumThresholds = 16
    /// The first stable release of MySQL 5.5. Older servers are not worth an error.
    private static let oldestServer = 50_508

    // MARK: Reading

    /// - Parameter offset: What to add to an index of the scanner to get an offset in the statement.
    mutating func observe(_ lexeme: SQLScanner.Lexeme, in scanner: SQLScanner, offset: Int) { observe(lexeme, in: scanner, offset, inside: []) }

    private mutating func observe(_ lexeme: SQLScanner.Lexeme, in scanner: SQLScanner, _ offset: Int, inside comments: [VersionComment]) {
        if lexeme.kind == .executableComment { return observe(VersionComment(lexeme.range, in: scanner.units), of: scanner, offset, inside: comments) }
        main.observe(lexeme, in: scanner, offset: offset)
        for index in others.indices where comments.allSatisfy(others[index].runs) { others[index].outline.observe(lexeme, in: scanner, offset: offset) }
    }

    private mutating func observe(_ comment: VersionComment, of scanner: SQLScanner, _ offset: Int, inside comments: [VersionComment]) {
        // It can have another one inside, but no server accepts a third level.
        if comment.isUnclear || comments.count == 2 { isUnclear = true }
        guard comment.audience != .nobody else { return }
        separate(at: comment)
        var inner = SQLScanner(units: Array(scanner.units[comment.code]), dialect: scanner.dialect, quoting: scanner.quoting)
        while let lexeme = inner.next() {
            if !Self.endsBeforeComment(lexeme, in: inner.units) { isUnclear = true }
            if [.whitespace, .lineComment, .blockComment].contains(lexeme.kind) { continue }
            if lexeme.kind == .executableComment, lexeme.defect == .unterminated || comments.count == 2 { continue }
            observe(lexeme, in: inner, offset + comment.code.lowerBound, inside: comments + [comment])
        }
    }

    /// The servers that run a comment read what it has as code, so for them a `*/` in a string or after `--` does not end it, and any
    /// other one does. The rest of the servers end it at the first `*/`. A dump has only comments that end at the same place for all.
    private static func endsBeforeComment(_ lexeme: SQLScanner.Lexeme, in units: [UInt16]) -> Bool {
        if lexeme.defect == .unterminated { return false }
        if lexeme.kind == .lineComment { return lexeme.range.upperBound < units.count }
        return lexeme.kind != .operator || units[lexeme.range.upperBound - 1] != .star || units.unit(at: lexeme.range.upperBound) != .slash
    }

    /// Makes a different reading for the versions that run the comment.
    private mutating func separate(at comment: VersionComment) {
        if others.isEmpty { others = [.mysql, .mariaDB, .tiDB].map { Reading(product: $0, outline: main) } }
        guard let version = comment.version, version > 0, !thresholds.contains(version) else { return }
        guard thresholds.count < Self.maximumThresholds else { return isUnclear = true }
        thresholds.insert(version)
        for index in others.indices where others[index].product != .tiDB && others[index].versions.contains(version) {
            var newer = others[index]
            newer.versions = version..<newer.versions.upperBound
            others[index].versions = others[index].versions.lowerBound..<version
            others.append(newer)
        }
    }

    // MARK: Results

    /// `main`, and what else some servers run instead of it.
    var all: [StatementOutline] {
        others.reduce(into: [main]) { if !$1.outline.isEmpty, !$0.contains($1.outline) { $0.append($1.outline) } }
    }

    /// Why nobody can say what the statement does without knowing the server, for people. `nil` if all of them run the same, or nothing.
    var ambiguity: String? {
        guard isUnclear || !others.isEmpty else { return nil }
        let subject = StatementSubject(main, dialect: .mysql), name = subject.temporarySummary.forDisplay
        if isUnclear { return "\(name) has version comments (/*!… */) that not all servers read in the same way. No dump has them like that." }
        if let other = all.lazy.map({ StatementSubject($0, dialect: .mysql) }).first(where: { !$0.isSame(as: subject) }) {
            return "This is \(name) for some servers and \(other.temporarySummary.forDisplay) for others, because of its version comments (/*!… */)."
        }
        let changes = QuotingTracker.changes(in: main, dialect: .mysql)
        let isForAll = others.allSatisfy { reading in
            reading.versions.upperBound <= Self.oldestServer || QuotingTracker.changes(in: reading.outline, dialect: .mysql) == changes
        }
        return isForAll ? nil : "Only some servers run this change of sql_mode or of the character set, so nobody knows how they read the rest of the file."
    }

    /// Some servers do not run all of it.
    var hasVersions: Bool { !others.isEmpty }

    /// Whether all servers run it, also the ones that skip every comment.
    fileprivate var isForEveryServer: Bool { !main.isEmpty && ambiguity == nil && others.allSatisfy { !$0.outline.isEmpty } }
}

public enum SQLVersionComments {
    /// Whether every server runs the text, which must be one statement for MySQL, and does the same to the same object. A comment like
    /// `/*!80000 … */` can have a part of it, but not the part that says what it is.
    /// - Parameter sqlMode: The one that the text is written for.
    public static func keepMeaning(of text: String, sqlMode: String = "") -> Bool {
        var scanner = SQLScanner(units: text.utf8.map(UInt16.init), dialect: .mysql, quoting: SQLQuoting(sqlMode: sqlMode))
        var readings = StatementReadings()
        while let lexeme = scanner.next() {
            if lexeme.defect == .unterminated { return false }
            if ![.whitespace, .lineComment, .blockComment].contains(lexeme.kind) { readings.observe(lexeme, in: scanner, offset: 0) }
        }
        return readings.isForEveryServer
    }
}
