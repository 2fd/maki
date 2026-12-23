import DBCore
import DBNet
import Foundation

typealias Bytes = ArraySlice<UInt8>

/// Reads replies as framed by `doc/protocol.txt` of the server: text lines, and data blocks of an announced length.
struct ReplyReader: Sendable {
    static let maximumLine = 64 << 10
    /// Servers accept items of up to 1 GB when started with `-I`; this client does not load them.
    static let maximumValue = ByteStream.defaultBufferLimit - 2

    let stream: ByteStream

    /// Throws when the server reports an error instead of a reply.
    nonisolated(nonsending) func line() async throws -> Bytes {
        let line = Bytes(try await stream.readLine(maxLength: Self.maximumLine))
        if let error = ServerReply.error(in: line) { throw error }
        return line
    }

    nonisolated(nonsending) func block(of count: Int) async throws -> Data {
        guard count <= Self.maximumValue else {
            throw DBError.protocolViolation("The server sent a value of \(count) bytes; the limit is \(Self.maximumValue).")
        }
        let block = try await stream.read(exactly: count + 2)
        guard block.suffix(2).elementsEqual([0x0D, 0x0A]) else {
            throw DBError.protocolViolation("The server sent a value that does not match its announced length.")
        }
        return Data(block.dropLast(2))
    }

    struct ItemHeader {
        var key: Data
        var flags: UInt64
        var cas: UInt64?
        var length: Int
    }

    /// `VALUE <key> <flags> <bytes> [<cas unique>]`, or `nil` for the `END` that closes the list.
    nonisolated(nonsending) func itemHeader(withCAS: Bool) async throws -> ItemHeader? {
        let line = try await line()
        if line.elementsEqual("END".utf8) { return nil }
        let fields = line.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false)
        guard fields.count == (withCAS ? 5 : 4), fields[0].elementsEqual("VALUE".utf8),
              let flags = UInt64(decimal: fields[2]), let length = Int(decimal: fields[3]) else { throw ServerReply.unexpected(line) }
        let cas = withCAS ? UInt64(decimal: fields[4]) : nil
        guard !withCAS || cas != nil else { throw ServerReply.unexpected(line) }
        return ItemHeader(key: Data(fields[1]), flags: flags, cas: cas, length: length)
    }

    /// Lines of `lru_crawler metadump`, which end in LF alone, unlike the rest of the protocol. `body` returns false to stop.
    /// Returns whether the dump reached its end; otherwise more lines are on their way. A silence is an error and not the end:
    /// the server may be slow, and an incomplete list would look complete.
    nonisolated(nonsending) func dump(idleTimeout: Duration, _ body: (Bytes) throws -> Bool) async throws -> Bool {
        var splitter = LineFeedSplitter()
        var isFirst = true
        while true {
            while let line = splitter.next() {
                if line.elementsEqual("END".utf8) {
                    guard splitter.isEmpty else { throw DBError.protocolViolation("The server sent data after the end of the key list.") }
                    return true
                }
                if line.starts(with: "key=".utf8) {
                    guard try body(line) else { return false }
                } else if line.starts(with: "NOTSTARTED".utf8) {
                    return true
                } else if !(isFirst && line.elementsEqual("OK".utf8)) {
                    throw ServerReply.crawlerStatus(in: line) ?? ServerReply.error(in: line) ?? ServerReply.unexpected(line)
                }
                isFirst = false
            }
            guard splitter.pendingCount <= Self.maximumLine else {
                throw DBError.protocolViolation("The server sent a line that is too long.")
            }
            splitter.append(try await withTimeout(idleTimeout, "The server stopped answering before the end of the key list.") {
                try await stream.read(upTo: 256 << 10)
            })
        }
    }
}

private struct LineFeedSplitter {
    private var buffer: [UInt8] = []
    private var position = 0

    var pendingCount: Int { buffer.count - position }
    var isEmpty: Bool { pendingCount == 0 }

    mutating func append(_ data: Data) {
        buffer.removeFirst(position)
        position = 0
        buffer.append(contentsOf: data)
    }

    /// The next complete line, without LF or CRLF.
    mutating func next() -> Bytes? {
        let start = position
        // `memchr` because dumps have millions of lines.
        let length = buffer.withUnsafeBytes { bytes -> Int? in
            guard let base = bytes.baseAddress, start < bytes.count else { return nil }
            return memchr(base + start, 0x0A, bytes.count - start).map { UnsafeRawPointer($0) - (base + start) }
        }
        guard let length else { return nil }
        position = start + length + 1
        let line = buffer[start..<start + length]
        return line.last == 0x0D ? line.dropLast() : line
    }
}

/// Lines that say how a command ended.
enum ServerReply {
    /// `ERROR`, `CLIENT_ERROR <text>` or `SERVER_ERROR <text>`; `nil` for any other line.
    static func error(in line: Bytes) -> DBError? {
        for code in ["ERROR", "CLIENT_ERROR", "SERVER_ERROR"] where line.starts(with: code.utf8) {
            let rest = line.dropFirst(code.utf8.count)
            guard rest.isEmpty || rest.first == UInt8(ascii: " ") else { continue }
            let message = printable(rest)
            // Answer to anything but the login of a server started with `-Y`.
            if message == "unauthenticated" {
                return .authentication("This server asks for a user and password, which is not supported for Memcached.")
            }
            guard message.isEmpty else { return .server(ServerError(message: message, code: code)) }
            return .server(ServerError(message: "The server rejected the command.", code: code,
                                       hint: code == "ERROR" ? "This server may be too old for it, or have it disabled." : nil))
        }
        return nil
    }

    /// `BUSY [message]` and `BADCLASS [message]`, answered by `lru_crawler`.
    static func crawlerStatus(in line: Bytes) -> DBError? {
        for code in [busyCode, "BADCLASS"] where line.starts(with: code.utf8) {
            let message = printable(line.dropFirst(code.utf8.count))
            return .server(ServerError(message: message.isEmpty ? "The server cannot list keys now." : message, code: code))
        }
        return nil
    }

    static let busyCode = "BUSY"

    static func unexpected(_ line: Bytes) -> DBError {
        // Only the first word: the rest could be stored data.
        .protocolViolation("The server sent an unexpected reply: “\(printable(line.prefix { $0 != 0x20 }.prefix(40)))”.")
    }

    /// Server text for a message: one line, without control or invisible characters, and at most 300 characters.
    static func printable(_ bytes: Bytes) -> String {
        let scalars = String(decoding: bytes, as: UTF8.self).unicodeScalars.lazy.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars.prefix(300))
        return String(text).split(separator: " ").joined(separator: " ")
    }
}

extension FixedWidthInteger {
    /// Digits only: no sign, no spaces, and it must fit.
    init?(decimal digits: some Collection<UInt8>) {
        guard !digits.isEmpty, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        self.init(String(decoding: digits, as: UTF8.self))
    }
}

extension DBValue {
    /// Text when the bytes are valid UTF-8.
    init(content: Data) {
        self = String(validating: content, as: UTF8.self).map(DBValue.text) ?? .bytes(content)
    }

    /// A number only when printing it gives the same text back.
    init(word: some Collection<UInt8>) {
        let text = String(decoding: word, as: UTF8.self)
        if let number = Int64(text), String(number) == text {
            self = .int(number)
        } else if let number = UInt64(text), String(number) == text {
            self = .uint(number)
        } else {
            self.init(content: Data(word))
        }
    }
}
