import DBCore
import Foundation

/// Why the tool ends without its data: what goes to the standard error, and the exit code.
struct Failure: Error {
    /// Stable, like `AgentErrorCode`. Adds `usage` and `cancelled`.
    var code: String
    var exitCode: Int32
    var message: String
    var reasons: [String] = []
    var server: ServerError?
    /// Where in the statement the server found the mistake.
    var place: Place?

    struct Place: Hashable {
        /// Both start at 1. The column counts characters.
        var line: Int, column: Int

        init?(utf16Offset: Int, in text: String) {
            guard (0...text.utf16.count).contains(utf16Offset) else { return nil }
            let before = String(decoding: Array(text.utf16.prefix(utf16Offset)), as: UTF16.self)
            let lines = before.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            line = lines.count
            column = (lines.last?.count ?? 0) + 1
        }
    }
}

extension Failure {
    init(_ error: AgentError, statement: String? = nil) {
        self.init(code: error.code.rawValue, exitCode: error.code.exitCode, message: error.message, reasons: error.reasons, server: error.server)
        if let statement, let position = error.server?.position { place = Place(utf16Offset: position, in: statement) }
    }

    init(_ error: SkillInstallerError) {
        let advice = switch error {
        case .edited: " Use --force to replace it."
        case .blocked: " Move it away, or choose another folder with --dir."
        case .failed: ""
        }
        let code = if case .failed = error { AgentErrorCode.fileError } else { AgentErrorCode.invalidFile }
        self.init(AgentError(code, error.localizedDescription + advice))
    }

    init(_ error: UsageError) {
        let help = [AppIdentity.cliName, error.command?.rawValue, "--help"].compactMap { $0 }.joined(separator: " ")
        self.init(code: "usage", exitCode: 2, message: "\(error.message) Run “\(help)” for help.")
    }

    /// 128 plus the number of the signal, as shells do.
    static func cancelled(by signal: Int32, _ message: String = "Cancelled before the approval.") -> Failure {
        Failure(code: "cancelled", exitCode: 128 + signal, message: message)
    }

    // MARK: Text

    /// JSON readers get one line, always the last one. The rest get text.
    func lines(for format: OutputFormat) -> [String] {
        switch format {
        case .json, .jsonl: [json]
        case .table, .csv: text
        }
    }

    private var text: [String] {
        let details = [server?.code, place.map { "line \($0.line), column \($0.column)" }].compactMap { $0 }.joined(separator: ", ")
        var lines = ["Error: \(message)" + (details.isEmpty ? "" : " (\(details))")]
        lines += reasons.map { "  \($0)" }
        if let detail = server?.detail { lines.append("  Detail: \(detail)") }
        if let hint = server?.hint { lines.append("  Hint: \(hint)") }
        return lines.map(TerminalText.escaped)
    }

    private var json: String { json() }

    /// - Parameter next: what an agent has to do about it, for a reader without exit codes.
    func json(next: String? = nil) -> String {
        struct Document: Encodable {
            struct Server: Encodable { var message: String; var code: String?; var detail: String?; var hint: String?; var line: Int?; var column: Int? }
            struct Body: Encodable { var code: String; var exitCode: Int32?; var message: String; var reasons: [String]?; var server: Server? }
            var error: Body
            var next: String?
        }
        let server = server.map {
            Document.Server(message: $0.message, code: $0.code, detail: $0.detail, hint: $0.hint, line: place?.line, column: place?.column)
        }
        return JSONFragment.encode(Document(error: .init(code: code, exitCode: next == nil ? exitCode : nil, message: message, reasons: reasons.isEmpty ? nil : reasons,
                                                         server: server), next: next))
    }
}

enum JSONFragment {
    /// Strings and numbers always can be encoded.
    static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return TerminalText.escapedJSON((try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null")
    }
}
