import Foundation

/// A JSON text as a flat list of nodes in reading order. It keeps numbers, repeated keys and the order as they are, and has no
/// recursion, so deep nesting cannot overflow the stack.
struct JSONOutline: Sendable {
    enum Kind: Sendable, Equatable { case object, array, string, number, bool, null }

    struct Node: Sendable {
        var kind: Kind
        /// Bytes of the name in the parent object, with quotes.
        var key: Range<Int>?
        /// Position in the parent.
        var position: Int
        /// Bytes of the value.
        var source: Range<Int>
        var depth: Int
        /// Index after the last descendant.
        var end: Int
        var childCount = 0

        var isContainer: Bool { kind == .object || kind == .array }
    }

    let bytes: [UInt8]
    private(set) var nodes: [Node] = []

    /// Past this, a tree is of no use and takes too much memory.
    static let maximumNodes = 500_000

    /// `nil` when the text is not JSON or has too many values.
    init?(_ text: String) {
        bytes = Array(text.utf8)
        guard parse() else { return nil }
    }

    /// Text of a name or of a simple value, without quotes and escapes, up to some length.
    func text(of range: Range<Int>, limit: Int = .max) -> String {
        guard bytes[range.lowerBound] == UInt8(ascii: "\"") else { return String(decoding: bytes[range], as: UTF8.self) }
        return JSONString.decode(bytes[(range.lowerBound + 1)..<(range.upperBound - 1)], limit: limit)
    }

    /// One value per line.
    func prettyPrinted() -> String {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count * 2)
        var open: [(end: Int, close: UInt8)] = []
        // Without a limit, a megabyte of brackets would take a terabyte of spaces.
        let indent = [UInt8](repeating: UInt8(ascii: " "), count: 2 * 32)
        func newLine() {
            output.append(UInt8(ascii: "\n"))
            output.append(contentsOf: indent.prefix(2 * open.count))
        }
        func closeContainers(before index: Int) {
            while let last = open.last, last.end <= index {
                open.removeLast()
                newLine()
                output.append(last.close)
            }
        }
        for (index, node) in nodes.enumerated() {
            closeContainers(before: index)
            if node.position > 0 { output.append(UInt8(ascii: ",")) }
            if node.depth > 0 { newLine() }
            if let key = node.key {
                output.append(contentsOf: bytes[key])
                output.append(contentsOf: ": ".utf8)
            }
            guard node.isContainer else { output.append(contentsOf: bytes[node.source]); continue }
            let (start, end) = node.kind == .object ? ("{", "}") : ("[", "]")
            output.append(contentsOf: start.utf8)
            if node.childCount == 0 { output.append(contentsOf: end.utf8) } else { open.append((node.end, end.utf8.first ?? 0)) }
        }
        closeContainers(before: nodes.count)
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: Parsing

    private mutating func parse() -> Bool {
        var index = 0
        /// Containers that are still open, as indexes of `nodes`.
        var open: [Int] = []
        while true {
            guard let start = nextToken(from: index) else { return false }
            index = start
            // A value, or the end of a container that has nothing yet.
            if let parent = open.last, nodes[parent].childCount == 0, bytes[index] == closer(of: parent) {
                index = close(&open, at: index)
            } else {
                var key: Range<Int>?
                if let parent = open.last, nodes[parent].kind == .object {
                    guard let end = stringEnd(from: index), let colon = nextToken(from: end), bytes[colon] == UInt8(ascii: ":"),
                          let value = nextToken(from: colon + 1) else { return false }
                    key = index..<end
                    index = value
                }
                guard nodes.count < Self.maximumNodes, let (kind, end) = value(at: index) else { return false }
                let position = open.last.map { nodes[$0].childCount } ?? 0
                if let parent = open.last { nodes[parent].childCount += 1 }
                nodes.append(Node(kind: kind, key: key, position: position, source: index..<end, depth: open.count, end: nodes.count + 1))
                index = end
                if kind == .object || kind == .array {
                    open.append(nodes.count - 1)
                    continue
                }
            }
            // After a value: a comma, or the end of one or more containers.
            while true {
                let next = nextToken(from: index)
                guard let parent = open.last else { return next == nil }
                guard let next else { return false }
                index = next
                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                    // `[1,]` is not JSON.
                    guard let value = nextToken(from: index), bytes[value] != closer(of: parent) else { return false }
                    break
                }
                guard bytes[index] == closer(of: parent) else { return false }
                index = close(&open, at: index)
            }
        }
    }

    private func closer(of node: Int) -> UInt8 { nodes[node].kind == .object ? UInt8(ascii: "}") : UInt8(ascii: "]") }

    private mutating func close(_ open: inout [Int], at index: Int) -> Int {
        let node = open.removeLast()
        nodes[node].end = nodes.count
        nodes[node].source = nodes[node].source.lowerBound..<index + 1
        return index + 1
    }

    private func nextToken(from start: Int) -> Int? {
        var index = start
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        return index < bytes.count ? index : nil
    }

    private func value(at index: Int) -> (Kind, Int)? {
        switch bytes[index] {
        case UInt8(ascii: "{"): return (.object, index + 1)
        case UInt8(ascii: "["): return (.array, index + 1)
        case UInt8(ascii: "\""): return stringEnd(from: index).map { (.string, $0) }
        default:
            var end = index
            while end < bytes.count, isWordPart(bytes[end]) { end += 1 }
            let word = bytes[index..<end]
            if word.elementsEqual("true".utf8) || word.elementsEqual("false".utf8) { return (.bool, end) }
            if word.elementsEqual("null".utf8) { return (.null, end) }
            return isNumber(word) ? (.number, end) : nil
        }
    }

    private func isWordPart(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte | 0x20) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") || byte == UInt8(ascii: ".")
    }

    /// `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`
    private func isNumber(_ word: ArraySlice<UInt8>) -> Bool {
        var rest = word
        func digits() -> Int {
            let count = rest.prefix { (0x30...0x39).contains($0) }.count
            rest = rest.dropFirst(count)
            return count
        }
        if rest.first == UInt8(ascii: "-") { rest = rest.dropFirst() }
        let startsWithZero = rest.first == UInt8(ascii: "0")
        let whole = digits()
        guard whole == 1 || (whole > 1 && !startsWithZero) else { return false }
        if rest.first == UInt8(ascii: ".") {
            rest = rest.dropFirst()
            guard digits() > 0 else { return false }
        }
        if let mark = rest.first, mark | 0x20 == UInt8(ascii: "e") {
            rest = rest.dropFirst()
            if let sign = rest.first, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { rest = rest.dropFirst() }
            guard digits() > 0 else { return false }
        }
        return rest.isEmpty
    }

    /// Index after the closing quote.
    private func stringEnd(from start: Int) -> Int? {
        guard bytes[start] == UInt8(ascii: "\"") else { return nil }
        var index = start + 1
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\""): return index + 1
            case UInt8(ascii: "\\"): index += 2
            case 0..<0x20: return nil
            default: index += 1
            }
        }
        return nil
    }
}

enum JSONString {
    /// Resolves the escapes. Broken ones become U+FFFD. A text that is cut ends in an ellipsis.
    static func decode(_ body: ArraySlice<UInt8>, limit: Int = .max) -> String {
        // One UTF-16 unit takes at most the six bytes of `\u0000`.
        let source = limit < body.count / 6 ? body.prefix(limit * 6) : body
        var units: [UInt16] = []
        var index = source.startIndex
        while index < source.endIndex {
            guard source[index] == UInt8(ascii: "\\") else {
                let end = source[index...].firstIndex(of: UInt8(ascii: "\\")) ?? source.endIndex
                units.append(contentsOf: String(decoding: source[index..<end], as: UTF8.self).utf16)
                index = end
                continue
            }
            let escape = index + 1 < source.endIndex ? source[index + 1] : 0
            index = min(index + 2, source.endIndex)
            switch escape {
            case UInt8(ascii: "n"): units.append(0x0A)
            case UInt8(ascii: "r"): units.append(0x0D)
            case UInt8(ascii: "t"): units.append(0x09)
            case UInt8(ascii: "b"): units.append(0x08)
            case UInt8(ascii: "f"): units.append(0x0C)
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): units.append(UInt16(escape))
            case UInt8(ascii: "u"):
                let digits = source[index...].prefix(4)
                units.append(digits.count == 4 ? UInt16(String(decoding: digits, as: UTF8.self), radix: 16) ?? 0xFFFD : 0xFFFD)
                index = digits.endIndex
            default: units.append(0xFFFD)
            }
        }
        guard units.count > limit || source.count < body.count else { return String(decoding: units, as: UTF16.self) }
        return String(decoding: units.prefix(limit), as: UTF16.self) + "…"
    }
}

public enum JSONFormatter {
    /// One value per line, with numbers, repeated keys and order untouched. `nil` when the text is not JSON.
    public static func pretty(_ text: String) -> String? { JSONOutline(text)?.prettyPrinted() }
}
