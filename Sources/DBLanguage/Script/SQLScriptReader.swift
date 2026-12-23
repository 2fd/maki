import DBCore
import Foundation

/// Reads an SQL file of any size, with the memory that its largest statement needs.
///
/// Literals, comments and terminators follow the rules of the server and of its client program, also after the file changes
/// `DELIMITER`, `standard_conforming_strings`, `sql_mode` or its character set. What would hide a mistake is an error: a literal or a
/// `COPY` that never ends, a zero byte, UTF-16.
///
/// It blocks the calling thread while it reads. When the task is cancelled, it throws `DBError.cancelled`.
public struct SQLScriptReader: Sendable {
    public static let defaultStatementLimit = 256 << 20

    private var input: ScriptInput
    private var splitter: SQLSplitter
    private var quoting: QuotingTracker
    private let dialect: SQLDialect
    private let statementLimit: Int
    /// The least that goes to the splitter at a time. A `COPY` hands back what is left of it.
    private let sliceSize: Int
    private var lines: LineCounter
    /// While the data of a `COPY` lasts.
    private var copy: CopyDataReader?
    /// What the splitter does not have any more of the current statement.
    private var pending = Data()
    /// Where the current statement starts, once somebody asked for its line.
    private var start: (position: Int, line: Int)?
    private var failure: (any Error)?

    /// Reads from the start of the file, and leaves the position of `input` as it is.
    /// - Parameters:
    ///   - statementLimit: Bytes from the start of a statement to its terminator, which counts too.
    ///   - chunkSize: How much of the file is read at a time, and about the most that a `copyData` has.
    /// - Throws: `DBError.unsupported` for a dialect whose files this app cannot read.
    public init(_ input: DumpReader, dialect: SQLDialect, statementLimit: Int = defaultStatementLimit, chunkSize: Int = 1 << 18) throws {
        guard dialect.has(.scripts) else { throw DBError.unsupported("This app cannot read SQL files of \(dialect.engine.displayName) yet.") }
        self.dialect = dialect
        self.statementLimit = statementLimit
        self.input = ScriptInput(try DumpReader(input.file), chunkSize: chunkSize)
        sliceSize = max(1, chunkSize / 16)
        quoting = QuotingTracker(dialect: dialect)
        splitter = SQLSplitter(scanner: SQLScanner(units: [], dialect: dialect), scriptLimit: statementLimit)
        try self.input.skipByteOrderMark()
        splitter.jump(to: self.input.position)
        lines = LineCounter(offset: self.input.position)
    }

    /// Bytes of the file up to the end of the last item.
    public var offset: Int64 { Int64(copy == nil ? splitter.position : input.position) }

    /// The next item, or `nil` at the end of the file. After an error it throws the same one again.
    public mutating func next() throws -> SQLScriptItem? {
        if let failure { throw failure }
        do {
            return try copy == nil ? nextStatement() : nextCopyData()
        } catch {
            failure = error
            throw error
        }
    }

    // MARK: Statements

    private mutating func nextStatement() throws -> SQLScriptItem? {
        while true {
            switch splitter.next() {
            case .starved: try feed()
            case .finished: return nil
            case .statement(let extent): return try finish(extent)
            case .clientCommand(let line):
                let isAccepted = line.isDirective || (dialect.has(.psqlCommands) && !line.isInsideStatement && Self.acceptedCommands.contains(line.name))
                let position = line.range.lowerBound
                return .clientCommand(SQLClientCommand(name: line.name, offset: Int64(position), line: self.line(of: position), isAccepted: isAccepted))
            case .defect(.tooLong(let position)): throw tooLong(at: position)
            case .defect(.zeroByte(let position)):
                throw DBError.file("Line \(line(of: position)) has a zero byte, so the file is not SQL text.")
            case .defect(.unterminated(let kind, let position)):
                let what = switch kind {
                case .blockComment, .executableComment: "comment"
                case .quotedIdentifier, .variable: "name in quotes"
                default: "string"
                }
                throw DBError.file("The file is cut: the \(what) that starts in line \(line(of: position)) never ends.")
            }
        }
    }

    /// What `pg_dump` writes. In `mysql`, `\.` runs another file.
    private static let acceptedCommands: Set = ["\\restrict", "\\unrestrict", "\\."]

    private mutating func finish(_ extent: StatementSplitter.Extent) throws -> SQLScriptItem {
        let line = line(of: extent.codeStart), length = extent.range.upperBound - extent.codeStart
        if pending.count < length {
            pending.append(splitter.bytes(from: extent.codeStart + pending.count, to: extent.range.upperBound))
        } else if pending.count > length {
            pending = Data(pending.prefix(length))
        }
        let statement = SQLScriptStatement(bytes: pending, offset: Int64(extent.codeStart), line: line, isTerminated: extent.isTerminated,
                                           readings: splitter.readings, dialect: dialect)
        (pending, start) = (Data(), nil)
        quoting.observe(splitter.readings.main)
        splitter.use(quoting.current)
        guard dialect.has(.copy), let target = CopyTarget(splitter.readings.main), target.isInput, target.place == .client else { return .statement(statement) }
        input.move(to: splitter.position)
        _ = lines.advance(to: splitter.position, in: splitter)
        copy = CopyDataReader(line: line)
        return .copy(statement)
    }

    /// Moves the text in the splitter forward. A token that did not fit is read again from its start, so each time it gets twice the text.
    private mutating func feed() throws {
        let start = splitter.codeStart ?? splitter.position
        let length = splitter.windowEnd - start
        // Rules look ahead a little, but the rest is before the terminator.
        guard length <= statementLimit + 64 else { throw tooLong(at: start) }
        _ = line(of: splitter.position)
        if let codeStart = splitter.codeStart {
            pending.append(splitter.bytes(from: codeStart + pending.count, to: splitter.position))
        }
        let unread = splitter.windowEnd - splitter.position
        var wanted = max(sliceSize, unread < 1 << 16 ? 0 : min(unread, statementLimit + 65 - length))
        repeat {
            let bytes = try input.available().prefix(wanted)
            input.advance(by: bytes.count)
            wanted -= bytes.count
            splitter.slide(adding: bytes, isLast: input.isAtEnd)
        } while wanted > 0 && !input.isAtEnd
    }

    private mutating func tooLong(at start: Int) -> DBError {
        let limit = Int64(statementLimit).formatted(.byteCount(style: .memory))
        return .file("Line \(line(of: start)) starts a statement or a comment longer than \(limit), which is the most that this app reads.")
    }

    /// The line of the start of the current statement, or of a place after it.
    private mutating func line(of position: Int) -> Int {
        if start == nil, let codeStart = splitter.codeStart { start = (codeStart, lines.advance(to: codeStart, in: splitter)) }
        if let start, start.position == position { return start.line }
        return lines.advance(to: position, in: splitter)
    }

    // MARK: COPY

    private mutating func nextCopyData() throws -> SQLScriptItem {
        if let piece = try copy?.next(from: &input) { return .copyData(piece) }
        lines.skip(to: input.position, newlines: copy?.newlines ?? 0)
        splitter.jump(to: input.position)
        copy = nil
        return .copyEnd
    }
}
