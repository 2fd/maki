import Foundation

/// `character_set_client`, as far as it decides where a token ends.
enum ClientCharacterSet: Hashable {
    case utf8, latin1
    /// They have characters whose second byte is a backslash or a backtick.
    case big5, shiftJIS, gbk
    case other

    init(name: String) {
        self = switch name.lowercased() {
        case "utf8", "utf8mb3", "utf8mb4": .utf8
        case "latin1": .latin1
        case "big5": .big5
        case "cp932", "sjis": .shiftJIS
        case "gbk", "gb18030": .gbk
        default: .other
        }
    }

    /// How many bytes to take together: the second one of a character escapes nothing and closes no name.
    func length(of byte: UInt8, before next: UInt8?) -> Int {
        guard let next else { return 1 }
        let isPair = switch self {
        case .utf8, .latin1, .other: false
        case .big5: (0xA1...0xF9).contains(byte) && ((0x40...0x7E).contains(next) || (0xA1...0xFE).contains(next))
        case .shiftJIS: ((0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)) && next >= 0x40 && next != 0x7F && next <= 0xFC
        case .gbk: (0x81...0xFE).contains(byte) && next >= 0x40 && next != 0x7F && next <= 0xFE
        }
        return isPair ? 2 : 1
    }

    /// Whether every server takes the bytes, which are not only ASCII and have no quotes around them, as one word. Some of them are blanks:
    /// 0xA0 in Latin-1 for MySQL, and the ones of Unicode for TiDB.
    func isWord(_ bytes: Data) -> Bool {
        switch self {
        case .utf8: String(validating: bytes, as: UTF8.self).map { !$0.unicodeScalars.contains(where: \.properties.isWhitespace) } ?? false
        case .latin1: !bytes.contains(0xA0)
        case .big5, .shiftJIS, .gbk, .other: false
        }
    }
}

/// Follows the `SET` statements of a file that change `character_set_client`.
struct CharacterSetTracker {
    private(set) var current = ClientCharacterSet.utf8
    /// `mysqldump` keeps it in a variable, and puts it back later.
    private var saved: [String: ClientCharacterSet] = [:]

    /// No dump has as many, and a file cannot make the table grow.
    private static let maximumVariables = 64

    /// - Throws: When the statement changes it, and nobody can say to which one without the server.
    mutating func observe(_ statement: Data) throws(UnreadableStatement) {
        var cursor = StatementCursor(statement, .init(characterSet: current))
        guard cursor.skip("SET") else { return }
        repeat {
            try readAssignment(&cursor)
            while !cursor.isAtEnd, !cursor.isAt(",") { cursor.pass() }
        } while cursor.skip(symbol: ",")
    }

    private mutating func readAssignment(_ cursor: inout StatementCursor) throws(UnreadableStatement) {
        if cursor.skip("NAMES") || cursor.skip("CHARSET") || cursor.skip("CHARACTER", "SET") || cursor.skip("CHAR", "SET") {
            guard let name = cursor.takeSetting() else { throw UnreadableStatement() }
            return current = ClientCharacterSet(name: name)
        }
        var isGlobal = false
        while cursor.isAt(anyOf: ["SESSION", "LOCAL", "GLOBAL", "PERSIST", "PERSIST_ONLY"]), !cursor.isAt("=", 1), !cursor.isAt(":", 1) {
            isGlobal = !cursor.isAt(anyOf: ["SESSION", "LOCAL"])
            cursor.advance()
        }
        guard var target = cursor.takeVariable() else { return }
        // `@@session . character_set_client`
        while cursor.skip(symbol: "."), let part = cursor.takeVariable() { target += ".\(part)" }
        cursor.skip(symbol: ":")
        guard cursor.skip(symbol: "=") else { return }
        if target.hasPrefix("@"), !target.hasPrefix("@@") {
            let value = readValue(&cursor)
            if value == nil || saved.count < Self.maximumVariables { saved[target] = value }
        } else if Self.isOfTheSession(target), !isGlobal {
            guard let value = readValue(&cursor) else { throw UnreadableStatement() }
            current = value
        }
    }

    /// `nil` if it is not only a name, or a variable that has one.
    private func readValue(_ cursor: inout StatementCursor) -> ClientCharacterSet? {
        guard let token = cursor.token(), cursor.token(1) == nil || cursor.isAt(",", 1) else { return nil }
        guard token.kind == .variable else { return token.kind == .number ? nil : cursor.takeSetting().map(ClientCharacterSet.init) }
        guard let name = cursor.takeVariable() else { return nil }
        return Self.isOfTheSession(name) ? current : saved[name]
    }

    private static func isOfTheSession(_ variable: String) -> Bool {
        ["character_set_client", "@@character_set_client", "@@session.character_set_client", "@@local.character_set_client"].contains(variable)
    }
}
