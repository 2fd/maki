import DBCore

/// Resumable lexer over UTF-16 units. It copies the rules of each server's own scanner (`scan.l` for Postgres,
/// `sql_lex.cc` for MySQL, `tokenize.c` for SQLite), because any disagreement about where a literal ends lets a statement
/// hide code from the read-only policy. Every call consumes at least one unit.
///
/// A text that does not fit in memory is read through a window: `isWhole` is false until its end is in `units`, and `slide` moves it.
struct SQLScanner {
    struct Lexeme {
        var kind: SQLToken.Kind
        var range: Range<Int>
        var defect: SQLToken.Defect?
    }

    /// MySQL and BigQuery read what follows `name.` as a plain name: `t.x'41'` is the column `x` and then a string.
    enum DotState { case none, dotIsSeparator, nameFollows }

    private(set) var units: [UInt16]
    let dialect: SQLDialect
    var quoting: SQLQuoting
    /// MySQL: the `DELIMITER` in force, if it is not `;`. It ends a word, as in `END$$`.
    var delimiter: [UInt16]?
    /// The text ends where `units` ends.
    private(set) var isWhole: Bool
    var position = 0 {
        didSet { dotState = .none }
    }
    var dotState = DotState.none
    /// Postgres: end of a run of `+` and `-` already known to be one-character operators.
    var signRunEnd = 0
    /// Some rule asked for a unit after the last one, so more text could have changed its decision.
    private var hasLookedPastEnd = false

    init(units: [UInt16], dialect: SQLDialect, quoting: SQLQuoting? = nil, delimiter: [UInt16]? = nil, isWhole: Bool = true) {
        self.units = units
        self.dialect = dialect
        self.quoting = quoting ?? SQLQuoting(dialect: dialect)
        self.delimiter = delimiter
        self.isWhole = isWhole
    }

    var isAtEnd: Bool { position >= units.count }

    /// `nil` at the end of `units`, and also when what follows them could change the token: the scanner then stays before it.
    /// - Parameter margin: Units that must follow the token too.
    mutating func next(margin: Int = 0) -> Lexeme? {
        guard !isAtEnd else { return nil }
        let start = (position: position, dotState: dotState, signRunEnd: signRunEnd)
        hasLookedPastEnd = false
        let lexeme = read()
        // Two pieces of whitespace mean the same as one.
        guard !isWhole, lexeme.kind != .whitespace, hasLookedPastEnd || units.count - position <= margin else { return lexeme }
        (position, dotState, signRunEnd) = start
        return nil
    }

    private mutating func read() -> Lexeme {
        if units[position].isSpace {
            return finish(.whitespace, at: units.end(from: position) { $0.isSpace })
        }
        return switch dialect {
        case .postgres: nextPostgres()
        case .mysql: nextMySQL()
        case .sqlite: nextSQLite()
        case .bigquery: nextBigQuery()
        }
    }

    /// Forgets the units before `position` and adds the next ones of the text.
    mutating func slide(adding bytes: some Collection<UInt8>, isLast: Bool) {
        let kept = (dotState: dotState, signRunEnd: signRunEnd - position)
        units.removeSubrange(..<position)
        units.append(contentsOf: bytes.lazy.map(UInt16.init))
        isWhole = isLast
        position = 0
        (dotState, signRunEnd) = kept
    }

    /// The unit at `index`, or nil outside the text. The rules must look ahead with this function, and not in `units`, unless the token
    /// then goes to the end of `units`.
    mutating func peek(at index: Int) -> UInt16? {
        if index < units.count { return index >= 0 ? units[index] : nil }
        hasLookedPastEnd = true
        return nil
    }

    mutating func finish(_ kind: SQLToken.Kind, at end: Int, _ defect: SQLToken.Defect? = nil) -> Lexeme {
        let start = position
        position = Swift.max(start + 1, Swift.min(end, units.count))
        return Lexeme(kind: kind, range: start..<position, defect: defect)
    }

    // MARK: Shared pieces

    struct Quoted {
        /// Index after the closing quote, or where the scan stopped.
        var end: Int
        var isClosed: Bool
        /// A quote follows a backslash: a server that honours backslash escapes ends this literal elsewhere.
        var hasBackslashBeforeQuote = false
    }

    /// Scans a quoted body starting at `start` (after the opening quote). A doubled quote stands for itself.
    /// - Parameter stopsAtNUL: the server treats the text as a C string, so nothing after a NUL is read.
    func quoted(from start: Int, by mark: UInt16, backslashEscapes: Bool, stopsAtNUL: Bool) -> Quoted {
        var index = start
        var isAfterOddBackslashes = false
        let wideCharacters = quoting.wideCharacters
        var result = Quoted(end: units.count, isClosed: false)
        while index < units.count {
            let unit = units[index]
            if unit == .nul, stopsAtNUL {
                result.end = index
                return result
            }
            if unit >= 0x80, let length = wideCharacters?.length(at: index, in: units) {
                isAfterOddBackslashes = false
                index += length
                continue
            }
            if unit == .backslash {
                if backslashEscapes {
                    index += units.unit(at: index + 1) == .nul && stopsAtNUL ? 1 : 2
                    continue
                }
                isAfterOddBackslashes.toggle()
                index += 1
                continue
            }
            if unit == mark {
                if isAfterOddBackslashes { result.hasBackslashBeforeQuote = true }
                guard units.unit(at: index + 1) == mark else {
                    result.end = index + 1
                    result.isClosed = true
                    return result
                }
                index += 1
            }
            isAfterOddBackslashes = false
            index += 1
        }
        return result
    }

    /// A bare word. Some compatible servers fold or skip characters outside ASCII that others keep in the name.
    mutating func word(endingAt end: Int, kind: SQLToken.Kind = .word) -> Lexeme {
        let isAmbiguous = units[position..<end].contains { $0 >= 0x80 && Self.isReadDifferently($0) }
        return finish(kind, at: end, isAmbiguous ? .ambiguous : nil)
    }

    /// Unicode spaces (TiDB skips them) and letters that change case into ASCII (CockroachDB folds `K` to `k`).
    private static func isReadDifferently(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: true
        case 0x130, 0x131, 0x17F, 0x212A: true
        default: false
        }
    }
}

/// The settings of a session that change where a literal ends.
struct SQLQuoting: Sendable, Hashable {
    /// A backslash escapes the next character of a plain string. Postgres: `standard_conforming_strings = off`. MySQL: unless `sql_mode`
    /// has `NO_BACKSLASH_ESCAPES`.
    var backslashEscapes: Bool
    /// MySQL, `ANSI_QUOTES`: `"x"` is a name.
    var doubleQuotesAreNames = false
    /// MySQL, for a script whose `character_set_client` is one of these. Only when the units are bytes.
    var wideCharacters: WideCharacterSet?

    init(dialect: SQLDialect) { backslashEscapes = dialect.has(.backslashEscapes) }
}
