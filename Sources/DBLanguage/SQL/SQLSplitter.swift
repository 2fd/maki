import DBCore
import Foundation

/// Finds where each statement of a text starts and ends. Every position is an offset in the whole text, also when the scanner has only
/// a window of it.
struct SQLSplitter {
    enum Step {
        case statement(StatementSplitter.Extent)
        /// Only in scripts.
        case clientCommand(ClientCommandLine)
        /// The text cannot be read from here on. Only in scripts.
        case defect(Defect)
        /// More text is needed: see `slide`.
        case starved
        case finished
    }

    /// A line for `psql` or `mysql`, not for the server.
    struct ClientCommandLine {
        var name: String
        var range: Range<Int>
        /// The statement goes on after the line.
        var isInsideStatement: Bool
        /// It is a `DELIMITER` that is in force from here on.
        var isDirective = false
    }

    enum Defect {
        case unterminated(SQLToken.Kind, at: Int)
        case zeroByte(at: Int)
        case tooLong(at: Int)
    }

    private(set) var scanner: SQLScanner
    /// Position of the first unit of the scanner.
    private(set) var origin = 0
    /// Where the code of the current statement starts, after the comments before it. `nil` between statements.
    private(set) var codeStart: Int?
    /// What the current statement says, or the last one when it ended. Only for scripts, whose units are bytes of UTF-8.
    private(set) var readings = StatementReadings()
    /// Of a statement or a comment in a script, in bytes. `nil` for other texts.
    private let limit: Int?
    private var start: Int?
    private var end = 0
    /// Nothing but blanks since the start of the line.
    private var isAtLineStart = true
    private var body: RoutineBody

    /// - Parameter scriptLimit: The text is a file for `psql` or `mysql`: it can have their commands, it must be complete, and none of its
    ///   statements can be longer than this.
    init(scanner: SQLScanner, scriptLimit: Int? = nil) {
        self.scanner = scanner
        limit = scriptLimit
        body = RoutineBody(dialect: scanner.dialect)
    }

    static func extents(in units: [UInt16], dialect: SQLDialect) -> [StatementSplitter.Extent] {
        var splitter = SQLSplitter(scanner: SQLScanner(units: units, dialect: dialect))
        var extents: [StatementSplitter.Extent] = []
        while case .statement(let extent) = splitter.next() { extents.append(extent) }
        return extents
    }

    var position: Int { origin + scanner.position }
    /// Where the text that the scanner has ends.
    var windowEnd: Int { origin + scanner.units.count }

    /// The bytes of a script between two positions, which must be in the window.
    func bytes(from start: Int, to end: Int) -> Data {
        var data = Data(count: end - start)
        data.withUnsafeMutableBytes { buffer in
            let target = buffer.bindMemory(to: UInt8.self).baseAddress
            _ = scanner.units.copyBytes(in: (start - origin)..<(end - origin), to: target) { UInt8(truncatingIfNeeded: $0) }
        }
        return data
    }

    mutating func slide(adding bytes: some Collection<UInt8>, isLast: Bool) {
        origin = position
        scanner.slide(adding: bytes, isLast: isLast)
    }

    /// Goes on from another place: the start of a line between two statements.
    mutating func jump(to position: Int) {
        scanner = SQLScanner(units: [], dialect: scanner.dialect, quoting: scanner.quoting, delimiter: scanner.delimiter, isWhole: false)
        origin = position
        isAtLineStart = true
    }

    mutating func use(_ quoting: SQLQuoting) { scanner.quoting = quoting }

    private var isScript: Bool { limit != nil }

    // MARK: Steps

    mutating func next() -> Step {
        while !scanner.isAtEnd {
            if let delimiter = scanner.delimiter {
                guard scanner.isWhole || scanner.units.count - scanner.position >= delimiter.count else { return .starved }
                if scanner.units.hasPrefix(delimiter, at: scanner.position) {
                    if let defect = excess(of: scanner.position..<(scanner.position + delimiter.count)) { return defect }
                    guard let extent = close(at: scanner.position, terminator: delimiter.count) else { continue }
                    return .statement(extent)
                }
            }
            if codeStart == nil, isAtLineStart, scanner.dialect.has(.mysqlCommands) {
                switch delimiterDirective() {
                case .absent: break
                case .cut: return .starved
                case .present(let delimiter, let lineEnd):
                    if let defect = excess(of: scanner.position..<lineEnd) { return defect }
                    scanner.delimiter = delimiter == [.semicolon] ? nil : delimiter
                    var line = takeLine(named: "DELIMITER", to: lineEnd)
                    line.isDirective = true
                    if isScript { return .clientCommand(line) }
                    continue
                }
            }
            guard let lexeme = scanner.next(margin: scanner.delimiter?.count ?? 0) else { return .starved }
            if codeStart != nil || lexeme.kind != .whitespace, let defect = excess(of: lexeme.range) { return defect }
            if let step = (isScript ? scriptStep(at: lexeme) : nil) ?? take(lexeme) { return step }
        }
        guard scanner.isWhole else { return .starved }
        return close(at: scanner.position, terminator: 0).map { .statement($0) } ?? .finished
    }

    /// The defect of a statement or comment that is too long at the end of the range.
    private func excess(of range: Range<Int>) -> Step? {
        guard let limit else { return nil }
        let start = codeStart ?? origin + range.lowerBound
        return origin + range.upperBound - start > limit ? .defect(.tooLong(at: start)) : nil
    }

    /// Adds the token to the statement, or ends the statement before it.
    private mutating func take(_ lexeme: SQLScanner.Lexeme) -> Step? {
        if lexeme.kind == .whitespace {
            isAtLineStart = isAtLineStart || scanner.units[lexeme.range].contains(where: \.isNewline)
            return nil
        }
        isAtLineStart = false
        switch lexeme.kind {
        case .lineComment, .blockComment:
            extend(over: lexeme.range)
        case .string, .bitString, .quotedIdentifier, .executableComment:
            body.observeOther()
            extend(overCode: lexeme)
        case .word:
            if body.needsWord { body.observe(word: scanner.units.keyword(in: lexeme.range)) } else { body.observeOther() }
            extend(overCode: lexeme)
        default:
            // Words end before the delimiter, but an operator can have it inside.
            if lexeme.kind == .operator, let delimiter = scanner.delimiter,
               let match = lexeme.range.dropFirst().first(where: { scanner.units.hasPrefix(delimiter, at: $0) }) {
                extend(overCode: .init(kind: lexeme.kind, range: lexeme.range.lowerBound..<match))
                return close(at: match, terminator: delimiter.count).map { .statement($0) }
            }
            if lexeme.range.count == 1 {
                let unit = scanner.units[lexeme.range.lowerBound]
                body.observe(symbol: unit)
                if unit == .semicolon, scanner.delimiter == nil, !body.isOpen {
                    return close(at: lexeme.range.lowerBound, terminator: 1).map { .statement($0) }
                }
            } else {
                body.observeOther()
            }
            extend(overCode: lexeme)
        }
        return nil
    }

    private mutating func extend(over range: Range<Int>) {
        start = start ?? origin + range.lowerBound
        end = origin + range.upperBound
    }

    private mutating func extend(overCode lexeme: SQLScanner.Lexeme) {
        extend(over: lexeme.range)
        let codeStart = codeStart ?? origin + lexeme.range.lowerBound
        if self.codeStart == nil {
            self.codeStart = codeStart
            readings = StatementReadings()
        }
        if isScript { readings.observe(lexeme, in: scanner, offset: origin - codeStart) }
    }

    /// `nil` when there is no code before the terminator.
    private mutating func close(at index: Int, terminator length: Int) -> StatementSplitter.Extent? {
        defer { startOver(at: index + length) }
        guard let start, let codeStart else { return nil }
        return .init(range: start..<end, end: length == 0 ? end : origin + index + length, codeStart: codeStart, isTerminated: length > 0)
    }

    private mutating func startOver(at index: Int) {
        start = nil
        codeStart = nil
        body = RoutineBody(dialect: scanner.dialect)
        if scanner.position != index { scanner.position = index }
    }

    // MARK: Lines for the client

    private enum Directive { case absent, cut, present(delimiter: [UInt16], lineEnd: Int) }

    /// `DELIMITER xx` alone on a line, between statements.
    private func delimiterDirective() -> Directive {
        let units = scanner.units, name = Array("DELIMITER".utf16)
        let isBlank = { (unit: UInt16) in unit.isSpace && !unit.isNewline }
        let nameEnd = units.end(from: scanner.position) { $0.isASCIILetter }
        let isCut = nameEnd == units.count && !scanner.isWhole
        guard units[scanner.position..<nameEnd].lazy.map(\.uppercasedASCII).elementsEqual(isCut ? name.prefix(nameEnd - scanner.position) : name[...]) else {
            return .absent
        }
        let value = units.end(from: nameEnd, while: isBlank)
        let valueEnd = units.end(from: value) { !$0.isSpace }
        let lineEnd = units.end(from: valueEnd) { !$0.isNewline }
        guard scanner.isWhole || lineEnd < units.count else { return .cut }
        // The limit keeps the search for the delimiter linear.
        guard value > nameEnd, valueEnd > value, valueEnd - value <= 32 else { return .absent }
        return .present(delimiter: Array(units[value..<valueEnd]), lineEnd: lineEnd)
    }

    /// What a script has besides statements.
    private mutating func scriptStep(at lexeme: SQLScanner.Lexeme) -> Step? {
        let units = scanner.units, start = lexeme.range.lowerBound
        if lexeme.defect == .unterminated {
            // A literal also ends at a zero byte.
            guard lexeme.range.upperBound == units.count else { return .defect(.zeroByte(at: origin + lexeme.range.upperBound)) }
            return .defect(.unterminated(lexeme.kind, at: origin + start))
        }
        guard lexeme.kind == .invalid || (lexeme.kind == .word && codeStart == nil && scanner.dialect.has(.mysqlCommands)) else { return nil }
        if units[start] == .nul { return .defect(.zeroByte(at: origin + start)) }
        let name: Range<Int>
        if units[start] == .backslash {
            // A letter of `mysql`, a word of `psql`.
            let wordEnd = scanner.dialect.has(.psqlCommands) ? units.end(from: start + 1) { $0.isASCIILetter || $0.isDigit || $0 == .underscore } : 0
            name = start..<max(wordEnd, start + 2)
        } else if lexeme.kind == .word, Self.mysqlCommands.contains(units.keyword(in: lexeme.range)) {
            name = lexeme.range
        } else {
            return nil
        }
        let lineEnd = units.end(from: start) { $0 != .lineFeed }
        guard scanner.isWhole || lineEnd < units.count else {
            scanner.position = start
            return .starved
        }
        if let defect = excess(of: start..<lineEnd) { return defect }
        return .clientCommand(takeLine(named: units.text(in: name.clamped(to: start..<min(lineEnd, start + 64))), to: lineEnd, from: start))
    }

    private mutating func takeLine(named name: String, to lineEnd: Int, from lineStart: Int? = nil) -> ClientCommandLine {
        let line = ClientCommandLine(name: name, range: (origin + (lineStart ?? scanner.position))..<(origin + lineEnd), isInsideStatement: codeStart != nil)
        // The comments before the line are about the line.
        if codeStart == nil { start = nil }
        scanner.position = lineEnd
        return line
    }

    /// The long names of the commands of `mysql`. No statement starts with any of them. `USE` and `HELP` are missing because the server
    /// has them too. `DELIMITER` is here for the lines that are not a valid directive.
    private static let mysqlCommands: Set = [
        "CHARSET", "CLEAR", "CONNECT", "DELIMITER", "EDIT", "EGO", "EXIT", "GO", "NOPAGER", "NOTEE", "NOWARNING", "PAGER", "PRINT", "PROMPT",
        "QUERY_ATTRIBUTES", "QUIT", "REHASH", "RESETCONNECTION", "SOURCE", "SSL_SESSION_DATA_PRINT", "STATUS", "SYSTEM", "TEE", "WARNINGS",
    ]
}
