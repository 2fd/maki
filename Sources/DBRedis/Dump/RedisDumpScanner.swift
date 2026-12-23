import CryptoKit
import DBCore
import Foundation

/// Reads a dump from start to end, holding one key and one part of its value at a time.
///
/// The file is hostile. Lines must be written exactly as the format says, so nothing in them has two readings, and sizes are checked
/// against the file before they are used.
struct RedisDumpScanner {
    struct Entry: Sendable, Hashable {
        var key: Data
        /// As `TYPE` says it.
        var type: String
        /// Milliseconds since 1970; `nil` when the key does not expire.
        var expiresAt: Int64?
        /// Bytes of the value.
        var size: Int
    }

    let header: RedisDumpHeader
    /// Set once `next` returned `nil`: the file is complete, and its content is the one that was written.
    private(set) var end: RedisDumpEnd?
    /// Bytes read so far.
    var offset: Int64 { source.offset }

    private var source: HashedSource
    private var lineNumber = 1
    private var keys = 0
    /// Bytes of the current value that `nextPart` has not returned.
    private var unread = 0

    /// A multiple of three, so that each part is a whole piece of base64.
    static let partSize = 768 << 10
    /// The longest that a page of `SCAN` can bring.
    private static let maximumKeyLength = ReplyBuilder.maximumBytes
    private static let maximumHeaderLength = 4096

    init(_ input: DumpReader) throws {
        source = HashedSource(input)
        guard try source.isNext(RedisDumpHeader.signature) else { throw DBError.file("This is not a dump of Redis.") }
        struct Format: Decodable { var version: Int }
        guard let line = try source.take(until: UInt8(ascii: "\n"), limit: Self.maximumHeaderLength),
              let format = try? JSONDecoder().decode(Format.self, from: line) else { throw Self.damaged(line: 1) }
        guard format.version == RedisDumpHeader.version else {
            throw DBError.file("This dump has version \(format.version) of the format, and only version \(RedisDumpHeader.version) can be read. "
                               + "Update \(AppIdentity.appName).")
        }
        guard let header = try? JSONDecoder().decode(RedisDumpHeader.self, from: line), header.product.isPlain, header.serverVersion.isPlain,
              header.database >= 0 else { throw Self.damaged(line: 1) }
        self.header = header
    }

    /// The next key, or `nil` at the end of a complete file. What nobody read of the previous value is skipped.
    mutating func next() throws -> Entry? {
        while try nextPart() != nil {}
        guard end == nil else { return nil }
        lineNumber += 1
        if try source.isNext(RedisDumpEnd.signature) {
            end = try readEnd()
            return nil
        }
        try expect(#"{"key":""#)
        let key = try field(until: "\"", limit: (Self.maximumKeyLength + 2) / 3 * 4)
        try expect(#","type":""#)
        let type = String(decoding: try field(until: "\"", limit: String.maximumPlainLength), as: UTF8.self)
        try expect(#","expiresAt":"#)
        let expiration = String(decoding: try field(until: ",", limit: 20), as: UTF8.self)
        try expect(#""size":"#)
        let size = try number()
        try expect(#""value":""#)
        guard let key = Data(base64Encoded: key), type.isPlain, expiration == "null" || Int64(expiration) != nil,
              let size, size >= 0, size <= source.size else { throw damaged }
        unread = size
        keys += 1
        if size == 0 { try expect(Self.lineEnd) }
        return Entry(key: key, type: type, expiresAt: Int64(expiration), size: size)
    }

    /// The next bytes of the value of the last key, or `nil` after all of them.
    mutating func nextPart() throws -> Data? {
        guard unread > 0 else { return nil }
        let size = min(unread, Self.partSize)
        guard let part = Data(base64Encoded: try source.take((size + 2) / 3 * 4)), part.count == size else { throw damaged }
        unread -= size
        if unread == 0 { try expect(Self.lineEnd) }
        return part
    }

    private static let lineEnd = "\"}\n"

    private mutating func readEnd() throws -> RedisDumpEnd {
        try expect(RedisDumpEnd.signature)
        let count = try number()
        try expect(#""leftOut":"#)
        guard let count, let leftOut = try number(), leftOut >= 0 else { throw damaged }
        let checksum = RedisDumpEnd.checksum(source.digest)
        guard try source.take(checksum.utf8.count).elementsEqual(checksum.utf8), count == keys else {
            throw DBError.file("The dump is damaged: its content is not the one that was written.")
        }
        guard try source.isAtEnd() else { throw DBError.file("The dump is damaged: there is something after its end.") }
        return RedisDumpEnd(keys: count, leftOut: leftOut)
    }

    // MARK: Pieces of a line

    private mutating func expect(_ text: String) throws {
        guard try source.take(text.utf8.count).elementsEqual(text.utf8) else { throw damaged }
    }

    private mutating func field(until end: Unicode.Scalar, limit: Int) throws -> Data {
        guard let field = try source.take(until: UInt8(ascii: end), limit: limit) else { throw damaged }
        return field
    }

    private mutating func number() throws -> Int? { Int(String(decoding: try field(until: ",", limit: 20), as: UTF8.self)) }

    static let cut = DBError.file("The dump is not complete: the file ends before its final line.")
    private var damaged: DBError { Self.damaged(line: lineNumber) }
    private static func damaged(line: Int) -> DBError { .file("The dump is damaged at line \(line).") }
}

/// A file read in order through a small buffer, with the hash of everything that was taken from it.
private struct HashedSource {
    private static let chunk = 1 << 20
    private let input: DumpReader
    private var buffer = Data()
    private var hasher = SHA256()

    init(_ input: DumpReader) {
        self.input = input
        input.seek(to: 0)
    }

    var size: Int64 { input.size }
    var offset: Int64 { input.offset - Int64(buffer.count) }
    /// Of what was taken so far.
    var digest: SHA256.Digest { hasher.finalize() }

    mutating func isAtEnd() throws -> Bool { try !fill(1) }

    /// Whether the next bytes are these ones. It does not take them.
    mutating func isNext(_ text: String) throws -> Bool { try fill(text.utf8.count) && buffer.starts(with: text.utf8) }

    mutating func take(_ count: Int) throws -> Data {
        guard try fill(count) else { throw RedisDumpScanner.cut }
        let taken = buffer.prefix(count)
        hasher.update(data: taken)
        buffer = buffer.dropFirst(count)
        return taken
    }

    /// The bytes before the next `byte`, which is taken too. `nil` when it is not in the first `limit` bytes.
    mutating func take(until byte: UInt8, limit: Int) throws -> Data? {
        var searched = 0
        while true {
            if let index = buffer.dropFirst(searched).firstIndex(of: byte) {
                let length = index - buffer.startIndex
                return length <= limit ? try take(length + 1).dropLast() : nil
            }
            searched = buffer.count
            guard searched <= limit else { return nil }
            guard try fill(searched + 1) else { throw RedisDumpScanner.cut }
        }
    }

    /// False when the file has fewer bytes than that.
    private mutating func fill(_ count: Int) throws -> Bool {
        while buffer.count < count {
            guard !Task.isCancelled else { throw DBError.cancelled }
            let bytes = try input.read(upTo: Self.chunk)
            guard !bytes.isEmpty else { return false }
            // A slice keeps in memory what was taken from it.
            if buffer.startIndex > 0 { buffer = Data(buffer) }
            buffer.append(bytes)
        }
        return true
    }
}
