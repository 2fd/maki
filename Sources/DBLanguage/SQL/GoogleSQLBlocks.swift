/// Which semicolons of GoogleSQL do not end a request: the ones inside of a block, and all of them after a statement that only means something
/// to the ones that follow it, such as `DECLARE` or `CREATE TEMP FUNCTION`. BigQuery keeps nothing from one request to the next, so such a
/// text only works in one piece.
///
/// It is for the editor. Read-only refuses every text with a semicolon between two pieces of code, whatever this says.
struct GoogleSQLBlocks {
    private var blocks = 0
    /// Of the `CASE` expressions, whose `THEN`, `ELSE` and `END` are of no block.
    private var expressions = 0
    private var runsWhole = false
    /// The next word is the first one of a statement.
    private var isAtStart = true
    /// The last token is the first word of a statement, which can be the label of a loop.
    private var isAfterFirstWord = false
    /// The last token is a `BEGIN` that opened a block, or a transaction.
    private var isAfterBegin = false
    /// The last token is an `END`, and the kind of the block can come next.
    private var isAfterEnd = false
    private var isAfterDot = false
    /// The first words of a `CREATE`.
    private var creation: [String] = []

    var isOpen: Bool { runsWhole || blocks > 0 }

    /// - Parameter word: In ASCII uppercase.
    mutating func observe(word: String) {
        let wasAtStart = isAtStart, wasAfterBegin = isAfterBegin, wasAfterEnd = isAfterEnd, wasAfterDot = isAfterDot
        clearMarks()
        if wasAfterDot || (wasAfterEnd && Self.kinds.contains(word)) { return }
        if wasAfterBegin, word == "TRANSACTION" { return becomeTransaction() }
        if wasAtStart {
            isAfterFirstWord = true
            creation = word == "CREATE" ? [word] : []
            switch word {
            case "BEGIN", "LOOP", "REPEAT":
                blocks += 1
                isAtStart = true
                isAfterBegin = word == "BEGIN"
                return
            case "IF", "WHILE", "FOR", "CASE":
                blocks += 1
                return
            case "DECLARE", "SET":
                if blocks == 0 { runsWhole = true }
                return
            default: break
            }
        } else if !creation.isEmpty, creation.count < 4 {
            creation.append(word)
            if word == "TEMP" || word == "TEMPORARY" { runsWhole = true }
        }
        switch word {
        case "CASE": expressions += 1
        case "END":
            if expressions > 0 { expressions -= 1 } else if blocks > 0 {
                blocks -= 1
                isAfterEnd = true
            }
        case "THEN", "ELSE", "DO": isAtStart = expressions == 0 && blocks > 0
        case "BEGIN" where creation.contains("PROCEDURE"):
            blocks += 1
            isAtStart = true
        default: break
        }
    }

    mutating func observe(symbol: UInt16) {
        let wasAfterFirstWord = isAfterFirstWord, wasAfterBegin = isAfterBegin
        clearMarks()
        switch symbol {
        case .semicolon:
            // `BEGIN;` is the short form of `BEGIN TRANSACTION`.
            if wasAfterBegin { becomeTransaction() }
            isAtStart = true
            expressions = 0
            creation = []
        case .colon: isAtStart = wasAfterFirstWord
        case .dot: isAfterDot = true
        default: break
        }
    }

    mutating func observeOther() { clearMarks() }

    private mutating func clearMarks() { (isAtStart, isAfterFirstWord, isAfterBegin, isAfterEnd, isAfterDot) = (false, false, false, false, false) }

    private mutating func becomeTransaction() {
        blocks -= 1
        if blocks == 0 { runsWhole = true }
    }

    private static let kinds: Set = ["IF", "LOOP", "WHILE", "REPEAT", "FOR", "CASE"]
}
