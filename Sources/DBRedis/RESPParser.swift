import DBCore
import Foundation

/// Incremental RESP2 and RESP3 decoder. Bytes go in as they arrive and tokens come out, so a long reply is never held whole.
///
/// Everything it reads is hostile: lengths are checked before use and memory is taken only for bytes that arrived.
struct RESPParser {
    enum Aggregate: Sendable, Hashable { case list, map, attribute, push }

    enum Token: Sendable, Hashable {
        case value(RESPValue)
        /// A string that was not kept, because it is over `maximumStringLength` or the parser is discarding.
        case skipped(length: Int)
        /// Bytes of a long string as they arrive, when the parser is splitting; `remaining` is what the string still has. The last part ends it.
        case part(Data, remaining: Int)
        case open(Aggregate)
        case close
    }

    static let maximumDepth = 64
    /// Of a status, an error, a number or a length.
    static let maximumLineLength = 65_536
    /// Strings up to this length are never split.
    static let maximumWholeString = 64 << 10

    let maximumStringLength: Int
    /// While true, the bytes of strings are dropped as they arrive.
    var isDiscarding = false
    /// While true, long strings come out in parts, whatever their length.
    var isSplitting = false
    /// True while a string arrives that is not being kept.
    var isSkippingString: Bool { payload?.isKept == false || streamed?.isKept == false }

    private var buffer: [UInt8] = []
    private var position = 0
    /// Bytes after `position` already known to hold no line end.
    private var scanned = 0
    private var stack: [Frame] = []
    private var payload: Payload?
    private var streamed: Streamed?

    private struct Frame {
        let kind: Aggregate
        /// `nil` for a streamed aggregate, which ends with a period.
        var missing: Int?
        var count = 0
    }

    private struct Payload {
        enum Role { case string, verbatim, error, chunk }
        let role: Role
        let length: Int
        let isKept: Bool
        let isSplit: Bool
        var missing: Int
        var bytes = Data()
    }

    private struct Streamed {
        var bytes = Data()
        var length = 0
        var isKept: Bool
    }

    init(maximumStringLength: Int) { self.maximumStringLength = maximumStringLength }

    mutating func append(_ data: Data) {
        if position > 0 {
            buffer.removeSubrange(..<position)
            position = 0
        }
        buffer.append(contentsOf: data)
    }

    /// `nil` when more bytes are needed.
    mutating func next() throws(DBError) -> Token? {
        while true {
            if let frame = stack.last, frame.missing == 0 { return closeFrame() }
            if payload?.isSplit == true { return try takePart() }
            if payload != nil {
                guard try fillPayload() else { return nil }
                if let token = try finishPayload() { return token }
                continue
            }
            guard let line = try takeLine() else { return nil }
            if let token = try token(from: line) { return token }
        }
    }

    // MARK: Lines

    private mutating func takeLine() throws(DBError) -> ArraySlice<UInt8>? {
        let start = position
        guard let lineFeed = buffer[(start + scanned)...].firstIndex(of: 0x0A) else {
            scanned = buffer.count - start
            guard scanned <= Self.maximumLineLength else { throw Self.invalid("a line is too long") }
            return nil
        }
        guard lineFeed - start <= Self.maximumLineLength else { throw Self.invalid("a line is too long") }
        guard lineFeed > start, buffer[lineFeed - 1] == 0x0D else { throw Self.invalid("a line has no proper end") }
        scanned = 0
        position = lineFeed + 1
        return buffer[start..<lineFeed - 1]
    }

    private mutating func token(from line: ArraySlice<UInt8>) throws(DBError) -> Token? {
        guard let type = line.first else { throw Self.invalid("an empty line") }
        let body = line.dropFirst()
        if streamed != nil, type != UInt8(ascii: ";") { throw Self.invalid("a streamed string was cut") }
        switch type {
        case UInt8(ascii: "+"): return completed(.status(String(decoding: body, as: UTF8.self)))
        case UInt8(ascii: "-"): return completed(.error(RedisError(Data(body))))
        case UInt8(ascii: ":"):
            guard let value = Int64(String(decoding: body, as: UTF8.self)) else { throw Self.invalid("a malformed integer") }
            return completed(.integer(value))
        case UInt8(ascii: "_"):
            guard body.isEmpty else { throw Self.invalid("a malformed null") }
            return completed(.null)
        case UInt8(ascii: "#"):
            guard body.count == 1, let letter = body.first, letter == UInt8(ascii: "t") || letter == UInt8(ascii: "f") else {
                throw Self.invalid("a malformed boolean")
            }
            return completed(.bool(letter == UInt8(ascii: "t")))
        case UInt8(ascii: ","):
            let text = String(decoding: body, as: UTF8.self)
            guard Double(text) != nil else { throw Self.invalid("a malformed number") }
            return completed(.double(text))
        case UInt8(ascii: "("):
            let digits = body.first == UInt8(ascii: "-") || body.first == UInt8(ascii: "+") ? body.dropFirst() : body
            guard !digits.isEmpty, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { throw Self.invalid("a malformed big number") }
            return completed(.bigNumber(String(decoding: body, as: UTF8.self)))
        case UInt8(ascii: "$"):
            if body.elementsEqual("-1".utf8) { return completed(.null) }
            if body.elementsEqual("?".utf8) {
                streamed = Streamed(isKept: !isDiscarding)
                return nil
            }
            try startPayload(.string, body)
        case UInt8(ascii: "="): try startPayload(.verbatim, body)
        case UInt8(ascii: "!"): try startPayload(.error, body)
        case UInt8(ascii: ";"):
            guard streamed != nil else { throw Self.invalid("a chunk outside a streamed string") }
            guard try Self.length(body) > 0 else { return finishStreamed() }
            try startPayload(.chunk, body)
        case UInt8(ascii: "*"):
            if body.elementsEqual("-1".utf8) { return completed(.null) }
            return try open(.list, body)
        case UInt8(ascii: "~"): return try open(.list, body)
        case UInt8(ascii: "%"): return try open(.map, body)
        case UInt8(ascii: "|"): return try open(.attribute, body)
        case UInt8(ascii: ">"): return try open(.push, body)
        case UInt8(ascii: "."):
            guard body.isEmpty, let frame = stack.last, frame.missing == nil else { throw Self.invalid("an unexpected end") }
            guard frame.kind == .list || frame.count.isMultiple(of: 2) else { throw Self.invalid("a map with a key and no value") }
            return closeFrame()
        default: throw Self.invalid("an unknown type")
        }
        return nil
    }

    // MARK: Strings

    private mutating func startPayload(_ role: Payload.Role, _ body: ArraySlice<UInt8>) throws(DBError) {
        let length = try Self.length(body)
        let isSplit = isSplitting && role == .string && !isDiscarding && length > Self.maximumWholeString
        let isKept = role == .chunk || isSplit || !isDiscarding && length <= maximumStringLength
        payload = Payload(role: role, length: length, isKept: isKept, isSplit: isSplit, missing: length)
    }

    /// Gives out what arrived of a split string. The last bytes wait for the line end, which proves that the length was right.
    private mutating func takePart() throws(DBError) -> Token? {
        guard var current = payload.take() else { return nil }
        let taken = min(current.missing, buffer.count - position)
        let end = position + taken
        let isLast = taken == current.missing
        guard taken > 0, !isLast || buffer.count - end >= 2 else {
            payload = current
            return nil
        }
        let bytes = Data(buffer[position..<end])
        position = end
        current.missing -= taken
        guard isLast else {
            payload = current
            return .part(bytes, remaining: current.missing)
        }
        try takeStringEnd()
        countElement()
        return .part(bytes, remaining: 0)
    }

    private mutating func takeStringEnd() throws(DBError) {
        guard buffer[position] == 0x0D, buffer[position + 1] == 0x0A else { throw Self.invalid("a string longer than announced") }
        position += 2
    }

    /// Moves the available bytes to the payload. True once it is complete, with its line end.
    private mutating func fillPayload() throws(DBError) -> Bool {
        guard var current = payload.take() else { return false }
        let taken = min(current.missing, buffer.count - position)
        if taken > 0 {
            let bytes = buffer[position..<position + taken]
            if current.role == .chunk { keepChunk(bytes) } else if current.isKept { current.bytes.append(contentsOf: bytes) }
            position += taken
            current.missing -= taken
        }
        payload = current
        guard current.missing == 0, buffer.count - position >= 2 else { return false }
        try takeStringEnd()
        return true
    }

    private mutating func finishPayload() throws(DBError) -> Token? {
        guard let done = payload.take() else { return nil }
        if done.role == .chunk { return nil }
        guard done.isKept else { return completed(skipping: done.length) }
        switch done.role {
        case .error: return completed(.error(RedisError(done.bytes)))
        case .verbatim:
            // Three letters with the format and a colon.
            guard done.length >= 4, done.bytes[3] == UInt8(ascii: ":") else { throw Self.invalid("a malformed verbatim string") }
            return completed(.string(Data(done.bytes.dropFirst(4))))
        case .string, .chunk: return completed(.string(done.bytes))
        }
    }

    private mutating func keepChunk(_ bytes: ArraySlice<UInt8>) {
        guard var current = streamed.take() else { return }
        current.length = current.length.addingReportingOverflow(bytes.count).partialValue
        if isDiscarding || current.length > maximumStringLength {
            current.isKept = false
            current.bytes = Data()
        }
        if current.isKept { current.bytes.append(contentsOf: bytes) }
        streamed = current
    }

    private mutating func finishStreamed() -> Token? {
        guard let done = streamed.take() else { return nil }
        return done.isKept ? completed(.string(done.bytes)) : completed(skipping: done.length)
    }

    // MARK: Aggregates

    private mutating func open(_ kind: Aggregate, _ body: ArraySlice<UInt8>) throws(DBError) -> Token {
        guard stack.count < Self.maximumDepth else { throw Self.invalid("too many nested levels") }
        guard kind != .push || stack.isEmpty else { throw Self.invalid("a push message inside a reply") }
        if body.elementsEqual("?".utf8), kind == .list || kind == .map {
            stack.append(Frame(kind: kind, missing: nil))
        } else {
            let count = try Self.length(body)
            let (elements, overflow) = count.multipliedReportingOverflow(by: kind == .map || kind == .attribute ? 2 : 1)
            guard !overflow else { throw Self.invalid("an impossible length") }
            stack.append(Frame(kind: kind, missing: elements))
        }
        return .open(kind)
    }

    private mutating func closeFrame() -> Token {
        let frame = stack.removeLast()
        // Attributes and pushes come in addition to the elements of a reply.
        if frame.kind == .list || frame.kind == .map { countElement() }
        return .close
    }

    private mutating func completed(_ value: RESPValue) -> Token {
        countElement()
        return .value(value)
    }

    private mutating func completed(skipping length: Int) -> Token {
        countElement()
        return .skipped(length: length)
    }

    private mutating func countElement() {
        guard let last = stack.indices.last else { return }
        stack[last].count &+= 1
        if let missing = stack[last].missing { stack[last].missing = missing - 1 }
    }

    private static func length(_ digits: ArraySlice<UInt8>) throws(DBError) -> Int {
        guard !digits.isEmpty, digits.count <= 18, digits.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw invalid("an impossible length")
        }
        return digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }

    private static func invalid(_ detail: String) -> DBError {
        .protocolViolation("This does not look like a Redis reply: \(detail).")
    }
}
