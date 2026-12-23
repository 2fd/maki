import DBCore
import Foundation
import Testing
@testable import DBAgent

/// CLI-4, and how errors look.
struct FailureTests {
    private func json(_ failure: Failure) throws -> [String: Any] {
        let lines = failure.lines(for: .json)
        #expect(lines.count == 1 && !lines[0].contains("\n"))
        let document = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        return try #require(document["error"] as? [String: Any])
    }

    @Test(arguments: AgentErrorCode.allCases)
    func everyErrorKeepsItsCode(_ code: AgentErrorCode) throws {
        let failure = Failure(AgentError(code, "Something."))
        #expect(failure.exitCode == code.exitCode && (1...7).contains(failure.exitCode))
        let error = try json(failure)
        #expect(error["code"] as? String == code.rawValue)
        #expect(error["exitCode"] as? Int == Int(code.exitCode))
        #expect(error["message"] as? String == "Something.")
        #expect(error["reasons"] == nil && error["server"] == nil)
    }

    @Test func usageAndCancellation() {
        let usage = Failure(UsageError(message: "No.", command: .query))
        #expect(usage.exitCode == 2 && usage.message == "No. Run “\(AppIdentity.cliName) query --help” for help.")
        #expect(Failure(UsageError(message: "No.")).message == "No. Run “\(AppIdentity.cliName) --help” for help.")
        #expect(Failure.cancelled(by: SIGINT).exitCode == 130)
    }

    @Test func whatTheServerSaid() throws {
        let server = ServerError(message: "column \"nme\" does not exist", code: "42703", detail: "Some detail.", hint: "Perhaps \"name\".", position: 11)
        let failure = Failure(AgentError(.serverError, server.message, reasons: ["The statements before may have run."], server: server), statement: "SELECT\n\"ñ\"\nnme")
        #expect(failure.lines(for: .table) == [
            "Error: column \"nme\" does not exist (42703, line 3, column 1)", "  The statements before may have run.", "  Detail: Some detail.", "  Hint: Perhaps \"name\".",
        ])
        #expect(failure.lines(for: .csv) == failure.lines(for: .table))
        let details = try #require(try json(failure)["server"] as? [String: Any])
        #expect(details["code"] as? String == "42703" && details["line"] as? Int == 3 && details["column"] as? Int == 1)
    }

    @Test(arguments: [(0, 1, 1), (6, 1, 7), (8, 2, 1), (10, 2, 2), (11, 2, 3)])
    func places(_ offset: Int, _ line: Int, _ column: Int) throws {
        let place = try #require(Failure.Place(utf16Offset: offset, in: "SELECT\r\n👍x"))
        #expect(place.line == line && place.column == column)
    }

    @Test(arguments: [-1, 7, Int.min, Int.max])
    func placesOutsideOfTheStatementAreIgnored(_ offset: Int) {
        #expect(Failure.Place(utf16Offset: offset, in: "SELECT") == nil)
    }

    @Test(arguments: OutputFormat.allCases)
    func errorsHaveNothingThatATerminalObeys(_ format: OutputFormat) throws {
        let hostile = "a\u{1b}[31m\u{9b}2J\u{202e}\nError: fake"
        let server = ServerError(message: hostile, code: hostile, detail: hostile, hint: hostile)
        let lines = Failure(AgentError(.serverError, hostile, reasons: [hostile], server: server)).lines(for: format)
        #expect(!lines.joined().unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.isBidiControl })
        #expect(!lines.dropFirst().contains { $0.hasPrefix("Error:") })
    }

    @Test func theErrorInJSONIsFaithful() throws {
        let hostile = "a\u{1b}\u{9b}\u{202e}\n\"b\" / \\"
        #expect(try json(Failure(AgentError(.serverError, hostile)))["message"] as? String == hostile)
    }
}
