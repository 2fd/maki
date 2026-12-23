import DBCore
import Foundation

/// Reads values from mongosh-like text or Extended JSON: relaxed object literals, regular expressions and the BSON
/// constructors. It pulls tokens one at a time, so memory follows the result and not the text. Nothing is evaluated.
struct MongoLiteralParser {
    static let maximumLength = 16 * 1024 * 1024
    /// Servers accept 100 levels of nesting in stored documents.
    static let maximumDepth = 100

    struct Argument {
        var value: MongoValue
        var position: Int
    }

    let units: [UInt16]
    /// Where the text to parse ends.
    let end: Int
    /// The next token that is not whitespace or a comment; nil at the end.
    private(set) var token: MongoScanner.Token?
    private var scanner: MongoScanner

    init(_ text: String) throws {
        let units = Array(text.utf16)
        try self.init(units: units, range: 0..<units.count)
    }

    init(units: [UInt16], range: Range<Int>) throws {
        guard range.count <= Self.maximumLength else {
            throw DBError.syntax(message: "The text is too long.", position: range.lowerBound)
        }
        self.units = units
        end = range.upperBound
        scanner = MongoScanner(units: units, position: range.lowerBound)
        try advance()
    }

    /// The only value in the text.
    mutating func wholeValue() throws -> MongoValue {
        let value = try value()
        guard token == nil else { throw unexpected() }
        return value
    }

    // MARK: Tokens

    mutating func advance() throws {
        while let next = scanner.next(), next.range.lowerBound < end {
            switch next.kind {
            case .whitespace: continue
            case .comment where next.isTerminated: continue
            case .comment: throw error("This comment is never closed.", at: next.range.lowerBound)
            default:
                token = next
                return
            }
        }
        token = nil
    }

    var position: Int { token?.range.lowerBound ?? end }

    func isSymbol(_ symbol: UInt16) -> Bool {
        guard let token, token.kind == .symbol else { return false }
        return units[token.range.lowerBound] == symbol
    }

    mutating func take(_ symbol: UInt16) throws -> Bool {
        guard isSymbol(symbol) else { return false }
        try advance()
        return true
    }

    mutating func expect(_ symbol: UInt16) throws {
        guard try take(symbol) else {
            throw error("Expected \"\(String(decoding: [symbol], as: UTF16.self))\".", at: position)
        }
    }

    /// Text of the current token if it is a name.
    var name: String? {
        guard let token, token.kind == .name else { return nil }
        return units.text(in: token.range)
    }

    func error(_ message: String, at position: Int) -> DBError { .syntax(message: message, position: position) }

    func unexpected() -> DBError {
        guard let token else { return error("The text ends too soon.", at: end) }
        return error(token.kind == .string && !token.isTerminated ? "This text is never closed." : "Unexpected text.", at: token.range.lowerBound)
    }

    // MARK: Values

    /// An open `{`, `[` or constructor call. They live in an array and not in the call stack: nested text must never
    /// exhaust the small stacks of concurrency threads.
    private struct Container {
        enum Kind { case object, array, call(MongoConstructor) }
        var kind: Kind
        var start: Int
        var fields: [MongoDocument.Field] = []
        var keys: Set<[UInt8]> = []
        var elements: [MongoValue] = []
        /// Position of the first element, for errors about the arguments of a constructor.
        var firstElement: Int?

        var closing: UInt16 {
            switch kind {
            case .object: .closeBrace
            case .array: .closeBracket
            case .call: .closeParen
            }
        }
    }

    mutating func value() throws -> MongoValue {
        var open: [Container] = []
        while true {
            var completed: MongoValue
            if var container = try container() {
                guard open.count < Self.maximumDepth else { throw error("Too many nested levels.", at: container.start) }
                if try !take(container.closing) {
                    try readKey(into: &container)
                    open.append(container)
                    continue
                }
                completed = try close(container)
            } else {
                completed = try scalar()
            }
            // Hand the value to what contains it, closing every container that ends here.
            while true {
                guard var container = open.popLast() else { return completed }
                if case .object = container.kind {
                    container.fields[container.fields.count - 1].value = completed
                } else {
                    container.elements.append(completed)
                }
                if try take(.comma), !isSymbol(container.closing) {
                    try readKey(into: &container)
                    open.append(container)
                    break
                }
                try expect(container.closing)
                completed = try close(container)
            }
        }
    }

    /// Consumes the start of a container, or nothing when a scalar comes next.
    private mutating func container() throws -> Container? {
        let start = position
        if try take(.openBrace) { return Container(kind: .object, start: start) }
        if try take(.openBracket) { return Container(kind: .array, start: start) }
        guard var name else { return nil }

        let isNew = name == "new"
        guard isNew || isFollowedByParenthesis else { return nil }
        try advance()
        if isNew {
            name = self.name ?? ""
            try advance()
        }
        guard let constructor = MongoConstructor(rawValue: name) else {
            throw error("Unknown function. JavaScript is not evaluated.", at: start)
        }
        if constructor == .date, !isNew { throw error("Use new Date(…) or ISODate(…).", at: start) }
        try expect(.openParen)
        return Container(kind: .call(constructor), start: start, firstElement: position)
    }

    private var isFollowedByParenthesis: Bool {
        var lookahead = scanner
        while let next = lookahead.next(), next.range.lowerBound < end {
            if next.kind != .whitespace, next.kind != .comment { return next.kind == .symbol && units[next.range.lowerBound] == .openParen }
        }
        return false
    }

    private mutating func readKey(into container: inout Container) throws {
        guard case .object = container.kind else { return }
        let start = position
        let key = try key()
        // JavaScript keeps the last one and BSON both; refusing avoids checking one and running the other.
        guard container.keys.insert(Array(key.utf8)).inserted else { throw error("This key appears twice.", at: start) }
        try expect(.colon)
        container.fields.append(.init(key: key, value: .null))
    }

    private func close(_ container: Container) throws -> MongoValue {
        switch container.kind {
        case .object: return try ExtendedJSONReader.value(from: MongoDocument(container.fields)) { error($0, at: container.start) }
        case .array: return .array(container.elements)
        case .call(let constructor):
            do {
                return try constructor.value(container.elements)
            } catch {
                throw self.error(error.message, at: container.elements.isEmpty ? container.start : container.firstElement ?? container.start)
            }
        }
    }

    private mutating func scalar() throws -> MongoValue {
        guard let token else { throw unexpected() }
        switch token.kind {
        case .string: return .string(try string())
        case .number: return try number(isNegative: false)
        case .regex: return try regex()
        case .name: return try constant()
        case .symbol where isSymbol(.minus) || isSymbol(.plus):
            let isNegative = isSymbol(.minus)
            try advance()
            return try number(isNegative: isNegative)
        default: throw unexpected()
        }
    }

    private mutating func constant() throws -> MongoValue {
        let start = position
        let value: MongoValue
        switch name {
        case "true": value = .bool(true)
        case "false": value = .bool(false)
        case "null": value = .null
        case "NaN": value = .double(.nan)
        case "Infinity": value = .double(.infinity)
        case "MinKey": value = .minKey
        case "MaxKey": value = .maxKey
        case "undefined": throw error("Use null instead of undefined.", at: start)
        default: throw error("Unknown name. Write text in quotes; JavaScript is not evaluated.", at: start)
        }
        try advance()
        return value
    }

    private mutating func key() throws -> String {
        guard let token else { throw unexpected() }
        let key: String
        switch token.kind {
        case .string: key = try string()
        case .name, .number:
            guard token.kind == .name || units[token.range].allSatisfy(\.isDigit) else { throw error("Write this key in quotes.", at: position) }
            key = units.text(in: token.range)
            try advance()
        default: throw error("Expected a key.", at: position)
        }
        // BSON keys end at a zero byte: the rest would be read as another field.
        guard !key.utf8.contains(0) else { throw error("A key cannot contain a null character.", at: token.range.lowerBound) }
        return key
    }

    /// `( value, … )` of a method, with an optional trailing comma.
    mutating func arguments() throws -> [Argument] {
        try expect(.openParen)
        var arguments: [Argument] = []
        while !isSymbol(.closeParen) {
            let start = position
            arguments.append(Argument(value: try value(), position: start))
            guard try take(.comma) else { break }
        }
        try expect(.closeParen)
        return arguments
    }

    // MARK: Literals

    mutating func string() throws -> String {
        guard let token, token.kind == .string, token.isTerminated else { throw unexpected() }
        var text: [UInt16] = []
        var index = token.range.lowerBound + 1
        let close = token.range.upperBound - 1
        while index < close {
            guard units[index] == .backslash else {
                text.append(units[index])
                index += 1
                continue
            }
            guard let escape = escape(at: index, close: close) else { throw error("Invalid escape sequence.", at: index) }
            text += escape.units
            index += escape.length
        }
        guard let string = String(validating: text, as: UTF16.self) else {
            throw error("This text has an incomplete Unicode character.", at: token.range.lowerBound)
        }
        try advance()
        return string
    }

    private func escape(at index: Int, close: Int) -> (units: [UInt16], length: Int)? {
        guard index + 1 < close else { return nil }
        let unit = units[index + 1]
        func hex(from start: Int, to end: Int) -> UInt32? {
            guard start < end, end <= close, end - start <= 6, units[start..<end].allSatisfy(\.isHexDigit) else { return nil }
            return UInt32(units.text(in: start..<end), radix: 16)
        }
        switch unit {
        case 0x6E /* n */: return ([.lineFeed], 2)
        case 0x72 /* r */: return ([.carriageReturn], 2)
        case 0x74 /* t */: return ([.tab], 2)
        case 0x62 /* b */: return ([0x08], 2)
        case 0x66 /* f */: return ([0x0C], 2)
        case 0x76 /* v */: return ([0x0B], 2)
        case .zero where index + 2 >= close || !units[index + 2].isDigit: return ([.nul], 2)
        case _ where unit.isDigit: return nil
        case 0x78 /* x */: return hex(from: index + 2, to: index + 4).map { ([UInt16($0)], 4) }
        case 0x75 /* u */ where units[index + 2] == .openBrace:
            let end = units.end(from: index + 3) { $0.isHexDigit }
            guard units[end] == .closeBrace, let scalar = hex(from: index + 3, to: end).flatMap(Unicode.Scalar.init) else { return nil }
            return (Array(String(scalar).utf16), end + 1 - index)
        case 0x75: return hex(from: index + 2, to: index + 6).map { ([UInt16($0)], 6) }
        // A backslash before a line break joins the lines.
        case .carriageReturn: return ([], units[index + 2] == .lineFeed ? 3 : 2)
        case .lineFeed: return ([], 2)
        default: return ([unit], 2)
        }
    }

    private mutating func number(isNegative: Bool) throws -> MongoValue {
        let start = position
        if isNegative, name == "Infinity" {
            try advance()
            return .double(-.infinity)
        }
        guard let token, token.kind == .number else { throw error("Expected a number.", at: start) }
        guard let value = Self.number(units.text(in: token.range), isNegative: isNegative) else {
            throw error("Invalid number.", at: start)
        }
        try advance()
        return value
    }

    /// Whole numbers take the smallest integer type that holds them, as Extended JSON defines, and `double` beyond 64 bits.
    private static func number(_ text: String, isNegative: Bool) -> MongoValue? {
        let sign = isNegative ? "-" : ""
        var digits = text.replacing("_", with: "")
        if digits.utf8.count != text.utf8.count, text.hasSuffix("_") || text.contains("__") { return nil }
        let isBigInt = digits.hasSuffix("n")
        if isBigInt { digits.removeLast() }

        func integer(_ value: Int64?) -> MongoValue? {
            guard let value else { return nil }
            if !isBigInt, let small = Int32(exactly: value) { return .int32(small) }
            return .int64(value)
        }
        if digits.hasPrefix("0"), digits.utf8.count > 1, let radix = [0x78: 16, 0x6F: 8, 0x62: 2][digits.utf8.dropFirst().first.map { $0 | 0x20 } ?? 0] {
            let body = digits.dropFirst(2)
            guard body.utf8.first.map({ $0 != 0x2B && $0 != 0x2D }) == true else { return nil }
            return integer(Int64(sign + body, radix: radix))
        }
        if digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) {
            // `010` is octal in some versions of JavaScript and decimal in others.
            guard digits == "0" || !digits.hasPrefix("0") else { return nil }
            if let value = Int64(sign + digits) { return integer(value) }
        }
        guard !isBigInt, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) || [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains($0) }),
              let value = Double(sign + digits), value.isFinite else { return nil }
        return .double(value)
    }

    private mutating func regex() throws -> MongoValue {
        guard let token else { throw unexpected() }
        guard token.isTerminated, let close = units[token.range].lastIndex(of: .slash), close > token.range.lowerBound else {
            throw error("This regular expression is never closed.", at: position)
        }
        let options = units.text(in: close + 1..<token.range.upperBound)
        guard let value = MongoValue.regex(units.text(in: token.range.lowerBound + 1..<close), validatingOptions: options) else {
            throw error("Unsupported regular expression option. Use i, m, s or x.", at: close + 1)
        }
        try advance()
        return value
    }
}

extension MongoValue {
    /// `nil` for unknown or repeated options, and for text that BSON cannot hold. Options are stored sorted.
    static func regex(_ pattern: String, validatingOptions options: String) -> MongoValue? {
        let letters = options.utf8.sorted()
        guard letters.allSatisfy("ilmsux".utf8.contains), Set(letters).count == letters.count, !pattern.utf8.contains(0) else { return nil }
        return .regex(pattern: pattern, options: String(decoding: letters, as: UTF8.self))
    }
}
