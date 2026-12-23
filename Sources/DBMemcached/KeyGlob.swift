import DBCore
import Foundation

/// Glob over the bytes of a key, with the syntax of Redis `SCAN`: `*`, `?`, `[a-z]`, `[^a]` and `\` to escape.
/// A `[` that is never closed is an ordinary character.
struct KeyGlob: Sendable, Hashable {
    fileprivate enum Element: Hashable {
        case byte(UInt8)
        case anyByte
        case anyRun
        case oneOf([ClosedRange<UInt8>], isNegated: Bool)
    }
    private var elements: [Element] = []

    /// `nil` or empty matches everything.
    init(_ pattern: String?) {
        var bytes = Array((pattern ?? "").utf8)[...]
        if bytes.isEmpty { elements = [.anyRun] }
        while let byte = bytes.popFirst() {
            switch byte {
            case UInt8(ascii: "*"):
                if elements.last != .anyRun { elements.append(.anyRun) }
            case UInt8(ascii: "?"): elements.append(.anyByte)
            case UInt8(ascii: "\\"): elements.append(.byte(bytes.popFirst() ?? byte))
            case UInt8(ascii: "["): elements.append(Self.bracket(&bytes) ?? .byte(byte))
            default: elements.append(.byte(byte))
            }
        }
    }

    /// The only key that matches, when the pattern has no wildcards.
    var literal: Data? {
        var key = Data()
        for element in elements {
            guard case .byte(let byte) = element else { return nil }
            key.append(byte)
        }
        return key
    }

    func matches(_ key: Data) -> Bool {
        let key = Array(key)
        var position = 0
        var index = 0
        /// Where to resume with one more byte inside the last `*`: enough to find any match, in time bounded by the square of the key length.
        var retry: (index: Int, position: Int)?
        while position < key.count {
            if index < elements.count, elements[index] == .anyRun {
                index += 1
                retry = (index, position)
            } else if index < elements.count, elements[index].accepts(key[position]) {
                index += 1
                position += 1
            } else if let last = retry {
                index = last.index
                position = last.position + 1
                retry = (last.index, last.position + 1)
            } else {
                return false
            }
        }
        return elements[index...].allSatisfy { $0 == .anyRun }
    }

    /// Consumes a set after its `[`; `nil`, consuming nothing, if it is not closed.
    private static func bracket(_ bytes: inout Bytes) -> Element? {
        var rest = bytes
        var ranges: [ClosedRange<UInt8>] = []
        let isNegated = rest.first == UInt8(ascii: "^")
        if isNegated { rest.removeFirst() }
        func literal(_ byte: UInt8) -> UInt8? { byte == UInt8(ascii: "\\") ? rest.popFirst() : byte }
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "]") {
                bytes = rest
                return .oneOf(ranges, isNegated: isNegated)
            }
            guard let low = literal(byte) else { return nil }
            guard rest.first == UInt8(ascii: "-"), let next = rest.dropFirst().first, next != UInt8(ascii: "]") else {
                ranges.append(low...low)
                continue
            }
            rest.removeFirst(2)
            guard let high = literal(next) else { return nil }
            ranges.append(min(low, high)...max(low, high))
        }
        return nil
    }
}

private extension KeyGlob.Element {
    func accepts(_ byte: UInt8) -> Bool {
        switch self {
        case .byte(let expected): byte == expected
        case .anyByte: true
        case .anyRun: false
        case .oneOf(let ranges, let isNegated): ranges.contains { $0.contains(byte) } != isNegated
        }
    }
}

enum KeyName {
    /// Bytes that are not UTF-8, and control characters, are shown as `\xNN`.
    static func display(_ key: Data) -> String {
        var text = String.UnicodeScalarView()
        func escape(_ bytes: some Sequence<UInt8>) {
            for byte in bytes { text.append(contentsOf: (byte < 16 ? "\\x0" : "\\x").unicodeScalars + String(byte, radix: 16).unicodeScalars) }
        }
        var parser = Unicode.UTF8.ForwardParser()
        var bytes = key.makeIterator()
        var consumed = key.startIndex
        while true {
            switch parser.parseScalar(from: &bytes) {
            case .valid(let encoded):
                let scalar = Unicode.UTF8.decode(encoded)
                consumed += encoded.count
                if scalar.properties.generalCategory == .control { escape(encoded) } else { text.append(scalar) }
            case .error(let length):
                escape(key[consumed..<consumed + length])
                consumed += length
            case .emptyInput:
                return String(text)
            }
        }
    }
}
