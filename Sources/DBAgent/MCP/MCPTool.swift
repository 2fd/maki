import DBCore

/// The tools of the server (MCP-2). A dump or a restore needs a file of whoever asks, so those are only in the command line.
enum MCPTool: String, CaseIterable, Sendable {
    case connections, schema, query

    /// The rows go straight to the context of the agent, and it pays for each one. A list of tables that is cut costs another approval.
    static let rowLimits = (query: 100, schema: 500)
    /// Longer ones would not fit in the time of a call.
    static let maximumTimeout = Duration.seconds(180)

    var definition: JSONValue {
        [
            "name": .string(rawValue), "title": .string(title), "description": .string(text),
            "inputSchema": ["type": "object", "properties": .object(properties.mapValues(\.schema)), "required": .array(properties.filter(\.value.isRequired).keys.sorted().map(JSONValue.string)),
                            "additionalProperties": false],
            // Of the tool, whatever the connection allows.
            "annotations": ["readOnlyHint": .bool(self != .query), "destructiveHint": .bool(self == .query), "idempotentHint": .bool(self != .query), "openWorldHint": false],
        ]
    }

    private var title: String {
        switch self {
        case .connections: "List the connections"
        case .schema: "Describe a table"
        case .query: "Run a statement"
        }
    }

    private var text: String {
        switch self {
        case .connections: MCPTexts.connections
        case .schema: MCPTexts.schema
        case .query: MCPTexts.query
        }
    }

    // MARK: Arguments

    private struct Property {
        var type: String
        var text: String
        var isRequired = false
        var range: ClosedRange<Int>?
        var usual: Int?

        var schema: JSONValue {
            var schema: [String: JSONValue] = ["type": .string(type), "description": .string(text)]
            if let range { (schema["minimum"], schema["maximum"]) = (.int(Int64(range.lowerBound)), .int(Int64(range.upperBound))) }
            if let usual { schema["default"] = .int(Int64(usual)) }
            if type == "string", isRequired { schema["minLength"] = 1 }
            return .object(schema)
        }
    }

    private var properties: [String: Property] {
        guard self != .connections else { return [:] }
        let timeout = AgentJob.defaultTimeout
        var all = [
            "connection": Property(type: "string", text: "An alias from the tool connections. Never a connection string.", isRequired: true),
            "reason": Property(type: "string", text: "Why you need it, in one sentence. The user reads it before approving.", isRequired: true),
            "database": Property(type: "string", text: "Another database of the same server. Only for servers that have several."),
            "timeout": Property(type: "integer", text: "Seconds for the statement, without the wait for the user.", range: 1...Int(Self.maximumTimeout / .seconds(1)), usual: Int(timeout / .seconds(1))),
        ]
        if self == .query {
            all["statement"] = Property(type: "string", text: "The statement. Comments at the start of a read are shown to the user apart: use them to explain a long one.", isRequired: true)
            all["limit"] = Property(type: "integer", text: "Most rows to return. They go to your context, so ask for few.", range: 1...10_000, usual: Self.rowLimits.query)
            all["no_transaction"] = Property(type: "boolean", text: "Save each statement when it ends. Only after an error says that the statement cannot run in a transaction. The user sees it in red.")
        } else {
            all["object"] = Property(type: "string", text: "A name, or schema.name. In BigQuery, dataset.table. Without it, the list of all.")
            all["limit"] = Property(type: "integer", text: "Most rows to return.", range: 1...10_000, usual: Self.rowLimits.schema)
        }
        return all
    }

    /// Throws what the agent can correct. The messages never repeat a value, which may be a connection string (CON-9).
    func request(_ arguments: [String: JSONValue]) throws(Failure) -> AgentRequest {
        let known = properties
        // Some clients send the ones that they leave out as null.
        let arguments = arguments.filter { $0.value != .null }
        guard arguments.keys.allSatisfy({ known[$0] != nil }) else {
            throw Self.mistake(known.isEmpty ? "“\(rawValue)” takes no arguments." : "There is an unknown argument. “\(rawValue)” takes \(known.keys.sorted().joined(separator: ", ")).")
        }
        for (name, property) in known.sorted(by: { $0.key < $1.key }) {
            guard let value = arguments[name] else {
                guard !property.isRequired else { throw Self.mistake("“\(name)” is missing.") }
                continue
            }
            switch property.type {
            case "string": guard let text = value.string, !text.allSatisfy(\.isWhitespace) else { throw Self.mistake("“\(name)” must be a text that is not empty.") }
            case "boolean": guard value.bool != nil else { throw Self.mistake("“\(name)” must be true or false.") }
            default:
                let range = property.range ?? 1...Int(Int32.max)
                guard let number = value.integer, range.contains(number) else { throw Self.mistake("“\(name)” must be a whole number from \(range.lowerBound) to \(range.upperBound).") }
            }
        }
        guard self != .connections, let connection = arguments["connection"]?.string else { return .connections }
        guard !ArgumentParser.mayHaveCredentials(connection) else {
            throw Self.mistake("“connection” must be the alias of a connection, not a connection string or a name with “@”, “=”, “:” or “/”. The tool connections lists them.")
        }
        return .run(AgentJob(connection: connection, operation: arguments["statement"]?.string.map { .query(statement: $0) } ?? .schema(object: arguments["object"]?.string),
                             database: arguments["database"]?.string, reason: arguments["reason"]?.string,
                             rowLimit: arguments["limit"]?.integer ?? (self == .query ? Self.rowLimits.query : Self.rowLimits.schema),
                             timeout: arguments["timeout"]?.integer.map { .seconds($0) }, usesTransaction: arguments["no_transaction"]?.bool != true))
    }

    private static func mistake(_ message: String) -> Failure { Failure(code: "usage", exitCode: 2, message: message) }
}
