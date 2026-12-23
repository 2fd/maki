import Foundation

/// The code of a statement, token by token, as one of the servers that can get it reads it: without comments, and with what its version
/// comments have inside. It needs no more memory for a longer statement, so a statement never has to be cut to read it.
struct StatementScanner {
    enum Kind { case word, number, quotedName, string, doubleQuoted, variable, symbol }

    struct Token {
        let kind: Kind
        let range: Range<Int>
    }

    /// What decides where a token ends.
    struct Rules: Hashable {
        var server = Server.any
        var escapes = Escapes.everywhere
        var characterSet = ClientCharacterSet.utf8
    }

    /// Where a backslash hides the next character.
    enum Escapes: CaseIterable {
        case everywhere
        /// Not in `"…"`, with `ANSI_QUOTES`.
        case onlyInStrings
        /// `NO_BACKSLASH_ESCAPES`
        case nowhere
    }

    /// Who runs what a comment like `/*!80000 … */` has inside.
    enum Server: Hashable {
        /// Not a real one: it runs all that some server runs.
        case any
        case mysql(Int), mariaDB(Int)
        case tiDB

        static func all(from versions: Set<Int>) -> [Server] { [.tiDB] + versions.union([0]).flatMap { [.mysql($0), .mariaDB($0)] } }

        fileprivate func runs(_ letter: UInt8?, _ version: Int?) -> Bool {
            guard [nil, UInt8(ascii: "M"), UInt8(ascii: "T")].contains(letter), version.map(isForNobody) != true else { return false }
            switch self {
            case .any: return true
            case .tiDB: return letter != UInt8(ascii: "M")
            case .mysql(let own): return letter == nil && version ?? 0 <= own
            // Since 5.7, what is new in MySQL is different from what is new in MariaDB.
            case .mariaDB(let own):
                return letter != UInt8(ascii: "T") && version ?? 0 <= own && !(letter == nil && (50_700...99_999).contains(version ?? 0))
            }
        }
    }

    /// Higher than the version of any server.
    private static func isForNobody(_ version: Int) -> Bool { version == 99_999 || version / 10 == 99_999 }

    /// A statement that says so late what it is about is not one of a dump.
    static let reach = 8 << 20
    static let maximumVersions = 16

    let bytes: Data
    private let rules: Rules
    private var position = 0
    private var openComments = 0

    /// The versions in the comments so far. `nil` when it has none.
    private(set) var versions: Set<Int>?
    /// Some string so far would end in another place with other `Rules.escapes`.
    private(set) var dependsOnEscapes = false
    /// Nobody can say how the server reads it.
    private(set) var isUnclear = false

    init(_ bytes: Data, _ rules: Rules) {
        self.bytes = bytes.startIndex == 0 ? bytes : Data(bytes)
        self.rules = rules
    }

    private func byte(at index: Int) -> UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func next() -> Token? {
        while let byte = byte(at: position) {
            guard position < Self.reach else {
                isUnclear = true
                return nil
            }
            let start = position, following = self.byte(at: position + 1)
            switch byte {
            case 0x09...0x0D, 0x20: position += 1
            case UInt8(ascii: "#"): skipLine()
            case UInt8(ascii: "-") where following == byte && self.byte(at: position + 2).map({ $0 <= 0x20 || $0 == 0x7F }) ?? true: skipLine()
            case UInt8(ascii: "/") where following == UInt8(ascii: "*"): enterComment()
            case UInt8(ascii: "*") where openComments > 0 && following == UInt8(ascii: "/"):
                openComments -= 1
                position += 2
            case UInt8(ascii: "'"), UInt8(ascii: "\""), UInt8(ascii: "`"):
                skipQuoted(by: byte)
                let kind: Kind = byte == UInt8(ascii: "`") ? .quotedName : byte == UInt8(ascii: "'") ? .string : .doubleQuoted
                return Token(kind: kind, range: start..<position)
            case UInt8(ascii: "@"):
                skipVariable()
                return Token(kind: position == start + 1 ? .symbol : .variable, range: start..<position)
            case _ where Self.isWordPart(byte):
                skipWord()
                return Token(kind: bytes[start..<position].allSatisfy(Self.isDigit) ? .number : .word, range: start..<position)
            default:
                position += 1
                return Token(kind: .symbol, range: start..<position)
            }
        }
        return nil
    }

    // MARK: Comments

    private mutating func skipLine() { while let byte = byte(at: position), byte != UInt8(ascii: "\n") { position += 1 } }

    private mutating func enterComment() {
        var start = position + 2, letter: UInt8?
        if let mark = byte(at: start), Self.isLetter(mark), byte(at: start + 1) == UInt8(ascii: "!") {
            letter = mark
            start += 1
        }
        guard byte(at: start) == UInt8(ascii: "!") else { return skipComment(canNest: false) }
        start += 1
        let digits = bytes[start..<min(start + 6, bytes.count)].prefix(while: Self.isDigit)
        // With fewer digits, they are part of the code.
        let version = digits.count < 5 ? nil : digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        versions = versions ?? []
        if let version, !Self.isForNobody(version), versions?.contains(version) == false {
            guard versions?.count ?? 0 < Self.maximumVersions else { return giveUp() }
            versions?.insert(version)
        }
        guard rules.server.runs(letter, version) else { return skipComment(canNest: true) }
        openComments += 1
        position = start + (version == nil ? 0 : digits.count)
    }

    private mutating func skipComment(canNest: Bool) {
        var isNested = false
        position += 2
        while let byte = byte(at: position) {
            if byte == UInt8(ascii: "*"), self.byte(at: position + 1) == UInt8(ascii: "/") {
                position += 2
                guard isNested else { return }
                isNested = false
            } else if canNest, !isNested, byte == UInt8(ascii: "/"), self.byte(at: position + 1) == UInt8(ascii: "*") {
                isNested = true
                position += 2
            } else {
                position += 1
            }
        }
    }

    private mutating func giveUp() {
        isUnclear = true
        position = bytes.count
    }

    // MARK: Quotes and words

    /// Up to the closing quote, or to the end.
    private mutating func skipQuoted(by mark: UInt8) {
        let isEscaping = switch mark {
        case UInt8(ascii: "`"): false
        case UInt8(ascii: "'"): rules.escapes != .nowhere
        default: rules.escapes == .everywhere
        }
        position += 1
        while let byte = byte(at: position) {
            if byte >= 0x80 {
                position += rules.characterSet.length(of: byte, before: self.byte(at: position + 1))
            } else if byte == UInt8(ascii: "\\"), isEscaping {
                if self.byte(at: position + 1) == mark { dependsOnEscapes = true }
                position += 2
            } else {
                position += 1
                guard byte == mark else { continue }
                guard self.byte(at: position) == mark else { return }
                position += 1
            }
        }
        position = min(position, bytes.count)
    }

    private mutating func skipWord() {
        let start = position
        var isASCII = true
        while let byte = byte(at: position), Self.isWordPart(byte) {
            isASCII = isASCII && byte < 0x80
            position += byte < 0x80 ? 1 : rules.characterSet.length(of: byte, before: self.byte(at: position + 1))
        }
        position = min(position, bytes.count)
        if !isASCII, !rules.characterSet.isWord(bytes[start..<position]) { isUnclear = true }
    }

    /// `@name`, `@'name'`, `@@global.name`, and the host of an account.
    private mutating func skipVariable() {
        position += 1
        if byte(at: position) == UInt8(ascii: "@") { position += 1 }
        var canBeQuoted = true
        while let byte = byte(at: position) {
            if canBeQuoted, [UInt8(ascii: "'"), UInt8(ascii: "\""), UInt8(ascii: "`")].contains(byte) {
                skipQuoted(by: byte)
                canBeQuoted = false
            } else {
                guard byte == UInt8(ascii: ".") || (byte < 0x80 && Self.isWordPart(byte)) else { return }
                position += 1
                canBeQuoted = byte == UInt8(ascii: ".")
            }
        }
    }

    static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte & ~0x20) && byte < 0x80 }
    private static func isWordPart(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
    }
}
