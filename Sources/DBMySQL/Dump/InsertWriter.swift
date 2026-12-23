import DBCore
import Foundation
import Synchronization

/// Writes rows as `INSERT` statements of many rows. It keeps the row that it writes in memory, and no other.
///
/// The bytes of each value go to the file as the server sent them, without passing through a type of this app.
final class InsertWriter: RowSink {
    /// `max_allowed_packet` was 4 MB for years, and some servers still have less. A larger row goes alone in its statement.
    static let statementLimit = 1 << 20
    private static let bufferSize = 1 << 18
    private static let pieceSize = 1 << 16

    private struct State {
        var forms: [ColumnType.LiteralForm] = []
        var buffer: [UInt8] = []
        /// Bytes of the statement so far. Zero between statements.
        var statementSize = 0
        var largestStatement = 0
        var rows = 0
    }

    private let state = Mutex(State())
    private let output: DumpWriter
    private let head: [UInt8]
    private let columns: [DumpSource.Column]
    private let onProgress: @Sendable (_ rows: Int) -> Void

    /// - Parameters:
    ///   - columns: As they come in the rows. Without any, the rows have one value that goes nowhere.
    ///   - onProgress: Called each time that something goes to the file.
    init(table: String, columns: [DumpSource.Column], output: DumpWriter, onProgress: @escaping @Sendable (_ rows: Int) -> Void) {
        let dialect = SQLDialect.mysql
        head = Array("INSERT INTO \(dialect.quotedIdentifier(table)) (\(columns.map { dialect.quotedIdentifier($0.name) }.joined(separator: ", "))) VALUES\n".utf8)
        self.columns = columns
        self.output = output
        self.onProgress = onProgress
    }

    var rows: Int { state.withLock { $0.rows } }
    var largestStatement: Int { state.withLock { $0.largestStatement } }

    func begin(_ types: [ColumnType]) throws {
        guard types.count == max(1, columns.count) else { throw WireReader.malformed }
        state.withLock { $0.forms = zip(columns, types).map { $0.isAlwaysText ? .text : $1.literalForm } }
    }

    func add(_ row: Data) throws {
        try state.withLock { state in
            // Each byte of a value takes two at most, and its length in the packet leaves room for the quotes or for `NULL`.
            let longest = 2 * row.count + 5 * (columns.count + 1)
            if state.statementSize > 0, state.statementSize + longest > Self.statementLimit { try endStatement(&state) }
            if state.statementSize == 0 { try write(head[...], &state) } else { try write(",\n", &state) }
            try write(row, &state)
            state.rows += 1
        }
    }

    /// Must be called after the last row.
    func finish() throws {
        try state.withLock { state in
            if state.statementSize > 0 { try endStatement(&state) }
            try flush(&state)
        }
    }

    // MARK: Statements

    private func endStatement(_ state: inout State) throws {
        try write(";\n", &state)
        state.largestStatement = max(state.largestStatement, state.statementSize)
        state.statementSize = 0
    }

    private func flush(_ state: inout State) throws {
        guard !state.buffer.isEmpty else { return }
        try output.write(Data(state.buffer))
        state.buffer.removeAll(keepingCapacity: true)
        onProgress(state.rows)
    }

    private func write(_ text: StaticString, _ state: inout State) throws {
        try write(UnsafeRawBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)[...], &state)
    }

    private func write(_ bytes: ArraySlice<UInt8>, _ state: inout State) throws { try bytes.withUnsafeBytes { try write($0[...], &state) } }

    private func write(_ bytes: Slice<UnsafeRawBufferPointer>, _ state: inout State) throws {
        state.buffer.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes))
        state.statementSize += bytes.count
        if state.buffer.count >= Self.bufferSize { try flush(&state) }
    }

    // MARK: Values

    private func write(_ row: Data, _ state: inout State) throws {
        guard !columns.isEmpty else { return try write("()", &state) }
        var reader = WireReader(row)
        try row.withUnsafeBytes { bytes in
            for index in columns.indices {
                try write(index == 0 ? "(" : ",", &state)
                guard let range = try reader.rowFieldRange() else { try write("NULL", &state); continue }
                let value = bytes[(range.lowerBound - row.startIndex)..<(range.upperBound - row.startIndex)]
                switch state.forms[index] {
                case .number where Self.isNumber(value):
                    try write(value, &state)
                    // As an integer, a negative zero loses its sign.
                    if value.elementsEqual([UInt8(ascii: "-"), UInt8(ascii: "0")]) { try write("e0", &state) }
                case .bytes where !value.isEmpty: try writeHexadecimal(value, &state)
                case .number, .text, .bytes: try writeText(value, &state)
                }
            }
        }
        guard reader.isAtEnd else { throw WireReader.malformed }
        try write(")", &state)
    }

    /// `-12`, `1.50`, `.5`, `1.5e-7`. Anything else in a number would be code in the file.
    private static func isNumber(_ bytes: Slice<UnsafeRawBufferPointer>) -> Bool {
        var rest = bytes
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        func skipDigits() -> Int {
            let digits = rest.prefix(while: isDigit).count
            rest = rest.dropFirst(digits)
            return digits
        }
        if rest.first == UInt8(ascii: "-") { rest = rest.dropFirst() }
        var digits = skipDigits()
        if rest.first == UInt8(ascii: ".") {
            rest = rest.dropFirst()
            digits += skipDigits()
        }
        guard digits > 0 else { return false }
        guard rest.first == UInt8(ascii: "e") || rest.first == UInt8(ascii: "E") else { return rest.isEmpty }
        rest = rest.dropFirst()
        if rest.first == UInt8(ascii: "-") || rest.first == UInt8(ascii: "+") { rest = rest.dropFirst() }
        return skipDigits() > 0 && rest.isEmpty
    }

    private static let digits = Array("0123456789ABCDEF".utf8)

    private func writeHexadecimal(_ bytes: Slice<UnsafeRawBufferPointer>, _ state: inout State) throws {
        try write("0x", &state)
        var rest = bytes
        while !rest.isEmpty {
            let piece = rest.prefix(Self.pieceSize)
            rest = rest.dropFirst(piece.count)
            for byte in piece {
                state.buffer.append(Self.digits[Int(byte >> 4)])
                state.buffer.append(Self.digits[Int(byte & 15)])
            }
            state.statementSize += 2 * piece.count
            if state.buffer.count >= Self.bufferSize { try flush(&state) }
        }
    }

    /// The letter after the backslash for the characters that need one, and zero for the rest. In UTF-8, no part of a longer character
    /// is one of these bytes.
    private static let escapes: [UInt8] = {
        var letters = [UInt8](repeating: 0, count: 256)
        for (character, letter) in [(0x00, "0"), (0x0A, "n"), (0x0D, "r"), (0x1A, "Z"), (0x27, "'"), (0x5C, "\\")] { letters[character] = letter.utf8.first ?? 0 }
        return letters
    }()

    private func writeText(_ bytes: Slice<UnsafeRawBufferPointer>, _ state: inout State) throws {
        try write("'", &state)
        var rest = bytes
        while !rest.isEmpty {
            let plain = rest.prefix(Self.pieceSize).prefix { Self.escapes[Int($0)] == 0 }
            try write(plain, &state)
            rest = rest.dropFirst(plain.count)
            guard plain.count < Self.pieceSize, let special = rest.first else { continue }
            state.buffer.append(UInt8(ascii: "\\"))
            state.buffer.append(Self.escapes[Int(special)])
            state.statementSize += 2
            rest = rest.dropFirst()
        }
        try write("'", &state)
    }
}
