import DBCore
import Foundation
import Synchronization

/// Serves one MCP client over the standard streams (MCP-1). It is one more client of the app: each call is a request to the broker, which
/// decides, asks the user and logs as with any other one.
///
/// It speaks the version of 2026-07-28, where each request says its version, and the ones before it, which start with `initialize`.
actor MCPServer {
    struct Limits: Sendable {
        /// For a whole call, with the wait for the user. Claude Desktop is said to give up after 240 seconds. Ending before the client does means that
        /// the agent reads what happened, instead of a time limit that says nothing and makes it try again.
        var call = Duration.seconds(225)
        var progress = Duration.seconds(10)
        /// Of the rows of a reply. Claude Code writes a longer one to a file, which an agent without a shell cannot read.
        var bytes = 48 * 1024
    }

    static let version = "2026-07-28"
    /// Without 2025-03-26, where a server has to accept several messages in one.
    static let versionsWithHandshake = ["2025-11-25", "2025-06-18", "2024-11-05"]

    private struct ProtocolError: Error {
        var code: Int64, message: String
        var data: JSONValue? = nil
        static func invalidParameters(_ message: String) -> ProtocolError { ProtocolError(code: -32602, message: message) }
    }

    private struct Call {
        /// `nil` when the client cancelled it. It must not get a reply then.
        var id: JSONValue?
        let progress: MCPProgress
        var work: Task<Void, Never>?
    }

    private let caller: AppCaller
    private let input: Int32
    private let output: MCPOutput
    private let say: @Sendable (String) -> Void
    private let limits: Limits
    private var hadHandshake = false
    private var calls: [Int: Call] = [:]
    private var count = 0
    /// Statements that may have run, and whose reply nobody read. The next call with the same one hears it, once.
    private var unheard: Set<AgentJob> = []

    init(caller: AppCaller, input: Int32, output: Int32, limits: Limits = Limits(), say: @escaping @Sendable (String) -> Void = { _ in }) {
        self.caller = caller
        self.input = input
        self.output = MCPOutput(output)
        self.limits = limits
        self.say = say
    }

    /// Returns when the client closes its side, after taking back what was still waiting.
    func run() async {
        for await line in MCPInput.lines(of: input) { receive(line) }
        for (number, call) in calls { cancel(number, call) }
        for call in calls.values { await call.work?.value }
    }

    // MARK: Messages

    private func receive(_ line: MCPInput.Line) {
        guard case .message(let data) = line else { return reply(to: nil, .failure(ProtocolError(code: -32600, message: "The message is too large."))) }
        guard let message = try? JSONValue(parsing: data) else { return reply(to: nil, .failure(ProtocolError(code: -32700, message: "The message is not valid JSON."))) }
        guard let method = message["method"]?.string else {
            // A reply. This server asks nothing.
            guard message["result"] == nil, message["error"] == nil else { return }
            return reply(to: nil, .failure(ProtocolError(code: -32600, message: "The message is not a request.")))
        }
        let parameters = message["params"]?.object ?? [:]
        guard let id = message["id"] else {
            if method == "notifications/cancelled", let id = parameters["requestId"], let (number, call) = calls.first(where: { $0.value.id == id }) { cancel(number, call) }
            return
        }
        switch id {
        case .string, .int: break
        default: return reply(to: nil, .failure(ProtocolError(code: -32600, message: "The id must be a text or a whole number.")))
        }
        guard !calls.values.contains(where: { $0.id == id }) else { return reply(to: nil, .failure(ProtocolError(code: -32600, message: "There is another request with that id."))) }
        do throws(ProtocolError) {
            let isModern = try isModern(method, parameters)
            if method == "tools/call" { return try start(id, parameters, isModern: isModern) }
            reply(to: id, .success(try answer(method, parameters, isModern: isModern)), isModern: isModern)
        } catch { reply(to: id, .failure(error)) }
    }

    /// Whether the request says its version by itself. Throws if this server cannot attend it.
    private func isModern(_ method: String, _ parameters: [String: JSONValue]) throws(ProtocolError) -> Bool {
        let meta = parameters["_meta"]
        guard let version = meta?["io.modelcontextprotocol/protocolVersion"] else {
            guard hadHandshake || ["initialize", "ping"].contains(method) else {
                throw .invalidParameters("The version of the protocol is missing in “_meta”. This server supports \(Self.version), and \(Self.versionsWithHandshake.joined(separator: ", ")) after “initialize”.")
            }
            return false
        }
        guard version == .string(Self.version) else {
            throw ProtocolError(code: -32022, message: "Unsupported protocol version", data: ["supported": [.string(Self.version)], "requested": version])
        }
        guard meta?["io.modelcontextprotocol/clientCapabilities"]?.object != nil else { throw .invalidParameters("The capabilities of the client are missing in “_meta”.") }
        return true
    }

    private func answer(_ method: String, _ parameters: [String: JSONValue], isModern: Bool) throws(ProtocolError) -> [String: JSONValue] {
        // They only change with another version of this program.
        let cache: [String: JSONValue] = isModern ? ["ttlMs": 3_600_000, "cacheScope": "public"] : [:]
        switch method {
        case "initialize" where !isModern:
            guard let wanted = parameters["protocolVersion"]?.string else { throw .invalidParameters("The version of the protocol is missing.") }
            hadHandshake = true
            return ["protocolVersion": .string(Self.versionsWithHandshake.contains(wanted) ? wanted : Self.versionsWithHandshake[0]), "capabilities": ["tools": [:]],
                    "serverInfo": Self.info, "instructions": .string(MCPTexts.instructions)]
        case "ping" where !isModern: return [:]
        case "server/discover" where isModern:
            return cache.merging(["supportedVersions": [.string(Self.version)], "capabilities": ["tools": [:]], "instructions": .string(MCPTexts.instructions)]) { $1 }
        case "tools/list": return cache.merging(["tools": .array(MCPTool.allCases.map(\.definition))]) { $1 }
        default: throw ProtocolError(code: -32601, message: "Method not found")
        }
    }

    private static let info: JSONValue = ["name": .string(AppIdentity.cliName), "title": .string(AppIdentity.appName), "version": .string(AppIdentity.version)]

    private func reply(to id: JSONValue?, _ result: Result<[String: JSONValue], ProtocolError>, isModern: Bool = false) {
        var message: [String: JSONValue] = [:]
        message["id"] = id
        switch result {
        case .success(var result):
            if isModern { result.merge(["resultType": "complete", "_meta": ["io.modelcontextprotocol/serverInfo": Self.info]]) { $1 } }
            message["result"] = .object(result)
        case .failure(let error):
            var body: [String: JSONValue] = ["code": .int(error.code), "message": .string(error.message)]
            body["data"] = error.data
            message["error"] = .object(body)
        }
        output.send(message)
    }

    // MARK: Calls

    private func start(_ id: JSONValue, _ parameters: [String: JSONValue], isModern: Bool) throws(ProtocolError) {
        guard let tool = parameters["name"]?.string.flatMap(MCPTool.init) else {
            throw .invalidParameters("There is no tool with that name. The tools are \(MCPTool.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        guard let arguments = (parameters["arguments"] ?? [:]).object else { throw .invalidParameters("The arguments must be an object.") }
        let request: AgentRequest
        do {
            request = try tool.request(arguments)
            try checkIsNotRepeated(request)
        } catch { return reply(to: id, .success(Self.result(of: error)), isModern: isModern) }

        count += 1
        let number = count, progress = MCPProgress(token: parameters["_meta"]?["progressToken"], output: output)
        calls[number] = Call(id: id, progress: progress)
        calls[number]?.work = Task {
            let outcome = await perform(request, progress)
            progress.finish()
            if let id = calls.removeValue(forKey: number)?.id {
                reply(to: id, .success(outcome.result), isModern: isModern)
            } else if outcome.mayHaveRun, let statement = Self.statement(of: request) { unheard.insert(statement) }
        }
    }

    private func cancel(_ number: Int, _ call: Call) {
        call.progress.finish()
        calls[number]?.id = nil
        // The app closes its window, or stops the statement.
        call.work?.cancel()
    }

    private struct Outcome {
        var result: [String: JSONValue]
        var mayHaveRun = false
    }

    private func perform(_ request: AgentRequest, _ progress: MCPProgress) async -> Outcome {
        let last = Mutex<AgentProgress?>(nil)
        let reminder = Task { [limits] in
            while (try? await Task.sleep(for: limits.progress)) != nil { progress.repeat() }
        }
        defer { reminder.cancel() }
        do {
            let reply = try await withDeadline(limits.call) { [caller, say] in
                try await caller.perform(request, say: say) { step in
                    last.withLock { $0 = step }
                    progress.say(Self.description(of: step))
                }
            }
            return Outcome(result: try result(of: reply, to: request), mayHaveRun: true)
        } catch let error as Failure {
            return Outcome(result: Self.result(of: error))
        } catch let error as AgentError {
            let statement: String? = if case .run(let job) = request, case .query(let text) = job.operation { text } else { nil }
            return Outcome(result: Self.result(of: Failure(error, statement: statement)), mayHaveRun: error.code == .outcomeUnknown)
        } catch is DeadlineExceeded {
            return Outcome(result: Self.result(of: Failure(Self.late(after: last.withLock { $0 }, limits.call))))
        } catch {
            // Nobody reads the one of a call that was cancelled.
            return Outcome(result: Self.result(of: Failure(AgentError(.internalError, "\(AppIdentity.cliName) could not handle the reply of \(AppIdentity.appName)."))))
        }
    }

    /// Nothing was changed: the client says it in another way when it is not sure.
    private static func late(after step: AgentProgress?, _ limit: Duration) -> AgentError {
        switch step {
        case .waitingForApproval, .waitingForUnlock:
            AgentError(.expired, "The user did not answer in \(Int(limit / .seconds(1))) seconds, which is the limit of a call. The request was taken back, and nothing was run.")
        default: AgentError(.timeout, "It did not end in \(Int(limit / .seconds(1))) seconds, which is the limit of a call. It was stopped before it ran.")
        }
    }

    private static func description(of step: AgentProgress) -> String {
        switch step {
        case .waitingForUnlock: "\(AppIdentity.appName) is locked. Waiting for the user to unlock it"
        case .waitingForApproval: "Waiting for the user to approve it in \(AppIdentity.appName)"
        case .estimating: "Asking the service how much it reads"
        case .connecting: "Approved. Connecting"
        case .running, .readingFile, .transferring: "Running"
        }
    }

    // MARK: Repeated statements

    /// A call that was cancelled has no reply, so an agent may send its statement again without knowing that it ran.
    private func checkIsNotRepeated(_ request: AgentRequest) throws(Failure) {
        guard let statement = Self.statement(of: request), unheard.remove(statement) != nil else { return }
        throw Failure(AgentError(.outcomeUnknown, "An earlier call with this same statement was cancelled after it was approved, so it may have run. This one was not sent."))
    }

    /// What makes two calls the same.
    private static func statement(of request: AgentRequest) -> AgentJob? {
        guard case .run(let job) = request, case .query = job.operation else { return nil }
        return AgentJob(connection: job.connection, operation: job.operation, database: job.database)
    }

    // MARK: Results

    private func result(of reply: AgentReply, to request: AgentRequest) throws -> [String: JSONValue] {
        switch (reply, request) {
        case (.connections(let connections), .connections):
            let rendering = try Rendering(connections, as: .json)
            return Self.result([rendering.output] + rendering.remarks)
        case (.result(let whole), .run(let job)):
            // The user has a limit for this too, which is for what fits in the memory of a program.
            let reply = ResultTrimmer.trim(whole.results, rowLimit: .max, byteLimit: limits.bytes)
            let isList = if case .schema(.some) = job.operation { true } else { false }
            return Self.result([try Rendering(reply, as: .json, isList: isList).output] + (reply.notes.isEmpty ? whole.notes : reply.notes))
        default: throw Failure(AgentError(.internalError, "\(AppIdentity.appName) answered something else."))
        }
    }

    private static func result(_ texts: [String], isError: Bool = false) -> [String: JSONValue] {
        ["content": .array(texts.map { ["type": "text", "text": .string($0)] }), "isError": .bool(isError)]
    }

    /// As a result and not as an error of the protocol, which clients do not always show to the agent.
    private static func result(of failure: Failure) -> [String: JSONValue] {
        result([failure.json(next: AgentErrorCode(rawValue: failure.code).map(MCPTexts.next) ?? MCPTexts.nextAfterMistake)], isError: true)
    }
}
