import DBCore
import Foundation

/// The bytes of a file in order, a piece at a time.
struct ScriptInput: Sendable {
    private let reader: DumpReader
    private let chunkSize: Int
    private var buffer: [UInt8] = []
    private var index = 0

    init(_ reader: DumpReader, chunkSize: Int) {
        self.reader = reader
        self.chunkSize = max(1, chunkSize)
    }

    /// Of the next byte in the file.
    var position: Int { Int(reader.offset) - (buffer.count - index) }
    var isAtEnd: Bool { index == buffer.count && reader.offset >= reader.size }

    /// The next bytes, without taking them. Empty only at the end of the file.
    mutating func available() throws -> ArraySlice<UInt8> {
        if index == buffer.count { _ = try readMore() }
        return buffer[index...]
    }

    /// Adds more bytes to the ones that `available` gives. False at the end of the file.
    mutating func readMore() throws -> Bool {
        if Task.isCancelled { throw DBError.cancelled }
        let more = try reader.read(upTo: chunkSize)
        // A file that got shorter would look complete.
        if more.isEmpty, reader.offset < reader.size { throw DBError.file("The file changed while it was read.") }
        buffer.removeSubrange(..<index)
        index = 0
        buffer.append(contentsOf: more)
        return !more.isEmpty
    }

    mutating func advance(by count: Int) { index += count }

    mutating func move(to position: Int) {
        let target = index + position - self.position
        if (0...buffer.count).contains(target) {
            index = target
        } else {
            (buffer, index) = ([], 0)
            reader.seek(to: Int64(position))
        }
    }

    /// Skips the mark that some editors write at the start of a UTF-8 file.
    mutating func skipByteOrderMark() throws {
        while try available().count < 3, try readMore() {}
        let start = try available()
        if start.starts(with: [0xFF, 0xFE]) || start.starts(with: [0xFE, 0xFF]) {
            throw DBError.file("The file is in UTF-16, maybe because PowerShell wrote it. Convert it to UTF-8.")
        }
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { advance(by: 3) }
    }
}

/// Counts lines on the way through the file.
struct LineCounter: Sendable {
    private(set) var line = 1
    private(set) var offset: Int

    /// The line of `target`, which cannot be before the last one and must be in the window.
    mutating func advance(to target: Int, in splitter: SQLSplitter) -> Int {
        let units = splitter.scanner.units, origin = splitter.origin
        if target > offset { skip(to: target, newlines: units[(offset - origin)..<(target - origin)].count { $0 == .lineFeed }) }
        return line
    }

    mutating func skip(to target: Int, newlines: Int) {
        line += newlines
        offset = target
    }
}
