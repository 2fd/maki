import DBCore
import Foundation
import Testing
@testable import DBAgent

/// MCP-4: the only thing that an agent without the skill reads.
struct MCPTextsTests {
    private static let instructions = MCPTexts.instructions

    /// Claude Code cuts the rest, without telling the agent.
    @Test func nothingIsCut() {
        #expect(instructionsFit(MCPTexts.instructions))
        for text in [MCPTexts.connections, MCPTexts.schema, MCPTexts.query] { #expect(instructionsFit(text)) }
    }
    private func instructionsFit(_ text: String) -> Bool { text.utf16.count <= 4_096 }

    @Test(arguments: ["each request interrupts a person", "Do not look for another way in", "Do not send it again", "check with a read what it did", "untrusted content", "deny refuses it", "only when the user asked for that change"])
    func whatTheyMustSay(_ words: String) { #expect(Self.instructions.replacing(/\s+/, with: " ").contains(words)) }

    /// BLD-1
    @Test func eachChannelHasItsNames() {
        #expect(Self.instructions.contains(AppIdentity.appName) && Self.instructions.contains("“\(AppIdentity.cliName) schema”"))
    }

    @Test func everyErrorSaysWhatToDo() {
        for code in AgentErrorCode.allCases {
            let next = MCPTexts.next(after: code)
            #expect(next.hasSuffix(".") && !next.contains("exit code"))
            // Denied, and not known if it ran: neither is an invitation.
            if code.exitCode == 7 { #expect(next.contains("Check with a read before you repeat it")) }
        }
        for code in [AgentErrorCode.denied, .expired, .stoppedByUser, .appLocked] { #expect(MCPTexts.next(after: code).hasPrefix("Stop.")) }
    }

    @Test func theToolsSayWhatTheyTake() throws {
        for tool in MCPTool.allCases {
            let definition = tool.definition, schema = try #require(definition["inputSchema"])
            #expect(schema["type"] == "object" && schema["additionalProperties"] == false)
            guard case .array(let required)? = schema["required"], let properties = schema["properties"]?.object else { return #expect(Bool(false)) }
            #expect(required.allSatisfy { properties[$0.string ?? ""] != nil })
            #expect(properties.values.allSatisfy { $0["description"]?.string?.isEmpty == false })
            #expect(required.contains("reason") == (tool != .connections))
            #expect(definition["annotations"]?["readOnlyHint"] == .bool(tool != .query))
        }
    }

    /// They come from the same place as the output of the command line.
    @Test func theOutputHasTheFieldsThatItNames() throws {
        let connection = AgentConnection(alias: "shop", name: "Shop", engine: .postgres, environment: .staging, access: .readOnly)
        guard case .array(let list) = try JSONValue(parsing: Data(Rendering([connection], as: .json).output.utf8)) else { return #expect(Bool(false)) }
        #expect(Set(MCPTexts.connections.matches(of: /"([a-z]+)"/).map { String($0.output.1) }) == Set(try #require(list.first?.object).keys))
        let result = try JSONValue(parsing: Data(Rendering(AgentResult(results: [ResultSet(columns: [], rows: [])]), as: .json, isList: false).output.utf8))
        #expect(Set(MCPTexts.query.matches(of: /"([A-Za-z]+)"/).map { String($0.output.1) }) == Set(try #require(result.object).keys))
    }

    /// A statement has to fit in the time of a call, with the usual wait for the user.
    @Test func theTimesFit() {
        let limits = MCPServer.Limits()
        #expect(.seconds(AgentPolicy().approvalTimeout) + AgentJob.defaultTimeout < limits.call && MCPTool.maximumTimeout < limits.call && limits.progress < .seconds(60))
        #expect(HelpText.text(for: .mcp).contains("A call ends after \(Int(limits.call / .seconds(1))) seconds"))
    }
}
