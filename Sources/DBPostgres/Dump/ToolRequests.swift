import DBCore
import DBLanguage
import Foundation

/// The messages of a tool, on their way to the server. They pass as they are, with these exceptions:
/// - Its goodbye, because it would close the connection of the session.
/// - In a restore, the settings that the server does not have, which newer tools always send.
/// - In a restore, the rows for a table without its schema, which only old archives have.
/// - In a restore, what the gate does not let through, which stops everything.
struct ToolRequests {
    /// `nil` for a dump, whose statements are all of the tool itself.
    struct RestoreRules: Sendable {
        var missingSettings: Set<String>
        var gate: RestoreGate
    }

    struct Passage {
        var data = Data()
        /// How many times the server will say that it is ready, for the messages of this passage.
        var requests = 0
        /// The last request ends the transaction. `nil` if none of them does anything.
        var endsWithCommit: Bool?
    }

    private static let headerSize = 5
    /// The same limit as the one of an SQL file.
    private static let maximumStatement = SQLScriptReader.defaultStatementLimit

    private var rules: RestoreRules?
    /// A message that has to be complete before it goes on.
    private var held = Data()
    /// What is left of a message that passes without being read.
    private var rest = 0
    private(set) var isFinished = false
    /// How the server reads what comes now. An archive can change it.
    var reading = RestoreGate.Reading()

    init(rules: RestoreRules?) { self.rules = rules }

    /// Whether the server has nothing but whole messages.
    var isBetweenMessages: Bool { rest == 0 }

    mutating func pass(_ data: Data) throws -> Passage {
        var input = data
        if !held.isEmpty {
            held.append(data)
            input = held
            held = Data()
        }
        var passage = Passage()
        /// From here to `index`, the bytes pass as they are.
        var start = input.startIndex, index = start
        while index < input.endIndex, !isFinished {
            if rest > 0 {
                let count = min(rest, input.endIndex - index)
                rest -= count
                index += count
                continue
            }
            guard input.endIndex - index >= Self.headerSize else { break }
            let length = input[(index + 1)..<(index + Self.headerSize)].reduce(0) { $0 << 8 | Int($1) } - 4
            guard length >= 0 else { throw DBError.protocolViolation("The tool sent a malformed message.") }
            let body = index + Self.headerSize, type = Unicode.Scalar(input[index])
            if rules != nil, type == "Q", length > Self.maximumStatement { throw DBError.unsupported("The archive has a statement that is too long.") }
            // What a restore has to read of it before it goes on.
            let needed = rules == nil ? 0 : type == "Q" ? length : type == "F" ? min(length, RestoreGate.callHead) : 0
            guard input.endIndex - body >= needed else {
                // Without a copy each time that a piece of it arrives.
                passage.data.append(input[start..<index])
                held = index == input.startIndex ? input : Data(input[index...])
                return passage
            }
            switch type {
            case "X":
                isFinished = true
                continue
            case "Q":
                guard rules != nil else { fallthrough }
                let statement = input[body..<(body + length)]
                // Without the zero at its end.
                let effect = try rules?.gate.check(Data(statement.dropLast()), reading)
                var replacement = try replacement(for: statement)
                if case .rewritten(let query) = effect { replacement = try FrontendMessage.query(query) }
                if let replacement {
                    passage.data.append(input[start..<index])
                    passage.data.append(replacement)
                    start = body + length
                }
                index = body + length
                passage.requests += 1
                if effect != .nothing { passage.endsWithCommit = effect == .commit }
            case "S", "F":
                if type == "F" { try rules?.gate.checkCall(input[body..<(body + needed)]) }
                (passage.requests, passage.endsWithCommit) = (passage.requests + 1, false)
                (index, rest) = (body, length)
            default:
                (index, rest) = (body, length)
            }
        }
        passage.data = passage.data.isEmpty ? input[start..<index] : passage.data + input[start..<index]
        if !isFinished, index < input.endIndex { held = Data(input[index...]) }
        return passage
    }

    // MARK: Statements of a restore

    /// `nil` if the statement can pass as it is.
    private func replacement(for statement: Data) throws -> Data? {
        guard statement.count < 200, statement.first == UInt8(ascii: "S"), let setting = SettingName(assignedBy: String(decoding: statement, as: UTF8.self)),
              rules?.missingSettings.contains(setting.name) == true else { return nil }
        // Something that every server has, and that the tool has just asked for.
        return try FrontendMessage.query("SET statement_timeout = 0")
    }
}

/// The setting of a `SET name = value`, in lowercase.
struct SettingName {
    let name: String
    /// The last word, without quotes.
    let value: String

    init?(assignedBy statement: String) {
        var words = statement.split { $0.isWhitespace || $0 == "=" }.map { $0.lowercased() }[...]
        guard words.popFirst() == "set" else { return nil }
        if words.first == "session" || words.first == "local" { words.removeFirst() }
        guard words.count >= 2, let name = words.first, let value = words.last else { return nil }
        self.name = name
        self.value = value.trimmingCharacters(in: ["'", "\"", ";", "\0"])
    }
}
