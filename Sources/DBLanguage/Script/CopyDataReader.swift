import DBCore
import Foundation

/// Reads what follows `COPY … FROM stdin;`: the rest of its line, which must be blank, and the data up to the line `\.`.
struct CopyDataReader: Sendable {
    /// Of the statement.
    let line: Int
    /// How many lines it has read.
    private(set) var newlines = 0
    private var isInData = false
    private var isAtLineStart = true

    init(line: Int) { self.line = line }

    /// The next piece, or `nil` after the end of the data.
    mutating func next(from input: inout ScriptInput) throws -> Data? {
        if !isInData { try skipFirstLine(of: &input) }
        while true {
            let available = try input.available()
            guard let first = available.first else { throw isCut }
            if isAtLineStart, first == 0x5C {
                if available.count < Self.longestMark, try input.readMore() { continue }
                if let mark = Self.marks.first(where: { available.starts(with: $0) }) ?? Self.marksBeforeEnd.first(where: available.elementsEqual) {
                    input.advance(by: mark.count)
                    newlines += 1
                    return nil
                }
            }
            let end = scan(available)
            input.advance(by: end - available.startIndex)
            return Data(available[..<end])
        }
    }

    private var isCut: DBError { .file("The file is cut: the data of the COPY in line \(line) never ends.") }

    private mutating func skipFirstLine(of input: inout ScriptInput) throws {
        while !isInData {
            let available = try input.available()
            guard !available.isEmpty else { throw isCut }
            let blank = available.prefix { $0 != 0x0A }
            // `psql` would run it after the data.
            guard blank.allSatisfy({ UInt16($0).isSpace }) else { throw DBError.file("Line \(line) has something else after COPY … FROM stdin.") }
            isInData = blank.count < available.count
            input.advance(by: blank.count + (isInData ? 1 : 0))
        }
        newlines += 1
    }

    /// `psql` also takes the mark without a line feed at the end of the file.
    private static let marks: [[UInt8]] = [Array("\\.\n".utf8), Array("\\.\r\n".utf8)], marksBeforeEnd: [[UInt8]] = [Array("\\.".utf8), Array("\\.\r".utf8)]
    private static let longestMark = 4

    /// Where the piece must end: before a line that may be the mark, or at the end of the bytes.
    private mutating func scan(_ bytes: ArraySlice<UInt8>) -> Int {
        let start = bytes.startIndex
        let length = bytes.withUnsafeBytes { buffer in
            var index = 0
            while let base = buffer.baseAddress, index < buffer.count, let found = memchr(base + index, 0x0A, buffer.count - index) {
                index = UnsafeRawPointer(found) - base + 1
                newlines += 1
                guard index < buffer.count, buffer[index] == 0x5C, index + 1 == buffer.count || buffer[index + 1] == 0x2E else { continue }
                return index
            }
            return buffer.count
        }
        isAtLineStart = length > 0 && bytes[start + length - 1] == 0x0A
        return start + length
    }
}
