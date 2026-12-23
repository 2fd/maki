import DBCore
import DBNet
import Foundation
import Synchronization

/// Lets a tool of PostgreSQL work over the connection of a session, which is already authenticated. The tool never knows the password, the
/// server or the tunnel: it finds a server that lets it in, and that is this object (DMP-5).
///
/// After the login, the bytes pass in both directions without being kept: who reads slowly slows the other side down.
final class PostgresToolBridge: Sendable {
    /// The connection of the session. Nobody else may use it until `attend` returns.
    struct Link: Sendable {
        let stream: ByteStream
        /// What the server said about itself, for the tool to know it too.
        let parameters: [String: String]
        /// Bytes that already arrived and nobody read.
        let unread: Data
        /// Asks the server to stop what it runs.
        let cancel: @Sendable () async -> Void
    }

    /// How everything was when the tool ended.
    struct Ending: Sendable {
        var exit = ToolProcess.Exit(code: 0, wasKilled: false)
        /// The tool connected here. If it did not, whatever it did was with somebody else.
        var wasServed = false
        /// The server waits for a request, so the session can go on with the connection. Otherwise it is closed.
        var isInStep = false
        var transaction = TransactionStatus.idle
        /// What changed since the start.
        var parameters: [String: String] = [:]
        /// Rows copied, by what the server says after each table.
        var rows = 0
        /// The last thing that the server complained about.
        var serverError: ServerReport?
        /// The connection with the server failed.
        var linkError: DBError?
        /// The bridge stopped the tool.
        var refusal: DBError?
        var commit = Commit.none
    }

    enum Commit: Sendable {
        case none
        /// The last request, and without an answer.
        case unanswered
        /// The last request, and the server confirmed it.
        case confirmed
        /// A transaction ended before its time.
        case early
    }

    /// One that works, and some to cancel.
    private static let maximumConnections = 8
    private static let loginLimit = Duration.seconds(10)
    /// How long the last bytes of a tool that ended can take to arrive.
    private static let exitPatience = Duration.seconds(1)
    /// How long the server has to stop, and how long to wait before asking again.
    private static let cancelPatience = Duration.seconds(10), cancelInterval = Duration.seconds(1)
    private static let readSize = 1 << 18

    private let listener: any ToolListener
    private let link: Link
    private let rules: ToolRequests.RestoreRules?
    /// The one of the session could cancel its statements, so the tool does not get it.
    private let key = BackendKey(processID: Int32.random(in: 1...Int32.max), secret: withUnsafeBytes(of: UInt32.random(in: .min ... .max)) { Data($0) })
    private let state = Mutex(State())

    fileprivate struct State {
        var ending = Ending()
        var isTaken = false
        /// Messages that the server did not answer to the end.
        var pending = 0
        var isCopyingIn = false
        /// The tool said goodbye.
        var isFinished = false
        /// Neither side is in the middle of a message.
        var isToolBetweenMessages = true, isServerBetweenMessages = true
        var work: (fromTool: Task<Void, Never>, fromServer: Task<Void, Never>)?
    }

    init(listener: any ToolListener, link: Link, rules: ToolRequests.RestoreRules?) {
        self.listener = listener
        self.link = link
        self.rules = rules
    }

    /// Rows copied until now.
    var rows: Int { state.withLock { $0.ending.rows } }

    /// Attends the tool until it ends. If it leaves something half done, also stops the server. Cancelling the task stops the tool.
    func attend(_ tool: ToolProcess) async -> Ending {
        // In a task that nobody cancels, because the end needs its time.
        let work = Task { await serve(tool) }
        return await withTaskCancellationHandler { await work.value } onCancel: { tool.stop() }
    }

    private func serve(_ tool: ToolProcess) async -> Ending {
        let accepting = Task { await acceptConnections(of: tool) }
        let exit = await tool.finish()
        listener.close()
        accepting.cancel()
        await accepting.value
        let isInStep = await settle(isClean: exit.isClean)
        return state.withLock { state in
            (state.ending.exit, state.ending.isInStep) = (exit, isInStep)
            return state.ending
        }
    }

    // MARK: Connections

    private func acceptConnections(of tool: ToolProcess) async {
        await withDiscardingTaskGroup { group in
            var count = 0
            while let (socket, process) = try? await listener.accept() {
                // While the tool runs, its number cannot belong to another process.
                guard process == tool.processID, tool.isRunning, count < Self.maximumConnections else {
                    socket.close()
                    continue
                }
                count += 1
                group.addTask { await self.welcome(socket) }
            }
        }
    }

    private func welcome(_ socket: LocalSocket) async {
        let login = try? await withTimeout(Self.loginLimit, "") { try await self.logIn(socket) }
        guard login == true else { return socket.close() }
        let fromServer = Task { await passAnswers(to: socket) }
        let fromTool = Task { await passRequests(from: socket) }
        state.withLock { state in
            state.work = (fromTool, fromServer)
            state.ending.wasServed = true
        }
    }

    /// The part of a server in “Start-up”, of the protocol of PostgreSQL. True if the connection is now ready to work.
    private func logIn(_ socket: LocalSocket) async throws -> Bool {
        // It can ask for encryption in two ways, and then it starts for real.
        for _ in 0..<3 {
            var head = ByteReader(ArraySlice(try await socket.read(exactly: 8)))
            let length = Int(try head.int32()), code = try head.int32()
            guard (8...10_000).contains(length) else { return false }
            let body = try await socket.read(exactly: length - 8)
            switch StartupCode(rawValue: code) {
            case .ssl, .gss:
                try await socket.write(Data("N".utf8))
            case .cancel:
                if body == key.encoded, state.withLock({ $0.pending > 0 }) { await link.cancel() }
                return false
            case nil:
                guard code >> 16 == 3 else {
                    try await socket.write(ToolGreeting.refusal("This version of the protocol is not supported.", code: "0A000"))
                    return false
                }
                guard state.withLock({ state in
                    defer { state.isTaken = true }
                    return !state.isTaken
                }) else {
                    try await socket.write(ToolGreeting.refusal("There is only one connection for the tool.", code: "53300"))
                    return false
                }
                try await socket.write(try ToolGreeting.welcome(protocolVersion: code, options: ToolGreeting.unknownOptions(in: body),
                                                             parameters: link.parameters, key: key))
                return true
            }
        }
        return false
    }

    private enum StartupCode: Int32 {
        case cancel = 80_877_102, ssl = 80_877_103, gss = 80_877_104
    }

    // MARK: Passing bytes

    private func passRequests(from socket: LocalSocket) async {
        var requests = ToolRequests(rules: rules)
        do {
            while !requests.isFinished {
                let data = try await socket.read(upTo: Self.readSize)
                guard !data.isEmpty else { return }
                // The answer to a change of it was noted before the tool got it.
                requests.reading = .init(hasStandardStrings: setting("standard_conforming_strings") != "off", encoding: setting("client_encoding"))
                let passage = try requests.pass(data)
                state.withLock { state in
                    // Before they leave, because the answer can come first.
                    state.note(passage)
                    state.isToolBetweenMessages = requests.isBetweenMessages
                    state.isFinished = requests.isFinished
                }
                try await link.stream.write(passage.data)
            }
        } catch {
            guard !Task.isCancelled, let refusal = error as? DBError else { return socket.close() }
            state.withLock { $0.stop(refusal) }
            try? await socket.write(ToolGreeting.refusal(refusal.localizedDescription, code: "0A000"))
            socket.close()
        }
    }

    private func setting(_ name: String) -> String? { state.withLock { $0.ending.parameters[name] } ?? link.parameters[name] }

    private func passAnswers(to socket: LocalSocket) async {
        var scanner = MessageScanner(), data = link.unread
        // Without the tool, the answers still say when the server stopped.
        var isToolListening = true
        do {
            while true {
                if !data.isEmpty {
                    var messages: [BackendMessage] = []
                    try scanner.scan(data) { messages.append($0) }
                    // First, because the tool can leave as soon as it reads them.
                    state.withLock { state in
                        for message in messages { state.note(message) }
                        state.isServerBetweenMessages = scanner.isBetweenMessages
                    }
                    if isToolListening {
                        do { try await socket.write(data) } catch { isToolListening = false }
                    }
                }
                data = try await link.stream.read(upTo: Self.readSize)
            }
        } catch {
            guard !Task.isCancelled else { return }
            state.withLock { $0.ending.linkError = error as? DBError ?? .connection("The connection failed.") }
            socket.close()
        }
    }

    // MARK: The end

    /// Returns whether the connection can still be used. If not, it is closed, and the server is not working for nobody.
    private func settle(isClean: Bool) async -> Bool {
        guard let work = state.withLock({ $0.work }) else {
            // The tool ended before it connected, so nothing passed.
            if !link.unread.isEmpty { link.stream.close() }
            return link.unread.isEmpty
        }
        // What it sent before leaving may still be on its way. After that nothing comes, although somebody else keeps the socket open.
        let timer = Task {
            try await Task.sleep(for: Self.exitPatience)
            work.fromTool.cancel()
        }
        await work.fromTool.value
        timer.cancel()
        let isDone = isClean && state.withLock { $0.isFinished && $0.pending == 0 }
        if !isDone { await stopServer() }
        // Before the connection closes: its reader would take that for a failure of the server.
        work.fromServer.cancel()
        await work.fromServer.value
        if isDone, link.stream.isOpen, state.withLock({ $0.isServerBetweenMessages && $0.ending.linkError == nil }) { return true }
        link.stream.close()
        return false
    }

    private func stopServer() async {
        // In these cases it waits for the rest of something, and to lose the connection is what stops it.
        guard state.withLock({ !$0.isCopyingIn && $0.isToolBetweenMessages }) else { return }
        let deadline = ContinuousClock.now + Self.cancelPatience
        while isWorking, .now < deadline {
            await link.cancel()
            let next = ContinuousClock.now + Self.cancelInterval
            while isWorking, .now < next { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private var isWorking: Bool { state.withLock { $0.pending > 0 && $0.ending.linkError == nil } }
}

private extension PostgresToolBridge.State {
    mutating func stop(_ reason: DBError) {
        switch reason {
        case .unsupported, .file: ending.refusal = reason
        // The tool does not speak well, and has more to say about it.
        default: return
        }
        // It wanted to go on after the end.
        if ending.commit == .confirmed || ending.commit == .unanswered { ending.commit = .early }
    }

    mutating func note(_ passage: ToolRequests.Passage) {
        pending += passage.requests
        // `pg_restore` still sends comments after the end.
        guard let endsWithCommit = passage.endsWithCommit else { return }
        if ending.commit == .confirmed { ending.commit = .early }
        if ending.commit != .early { ending.commit = endsWithCommit ? .unanswered : .none }
    }

    mutating func note(_ message: BackendMessage) {
        switch message {
        case .commandComplete(let tag):
            let words = tag.split(separator: " ")
            if words.count == 2, words[0] == "COPY", let count = Int(words[1]), count > 0 { ending.rows = ending.rows.addingReportingOverflow(count).partialValue }
            if tag == "COMMIT", ending.commit == .unanswered { ending.commit = .confirmed }
        case .readyForQuery(let status):
            if status == .idle, ending.transaction == .open, ending.commit == .none { ending.commit = .early }
            if ending.commit == .unanswered { ending.commit = .none }
            pending = max(0, pending - 1)
            isCopyingIn = false
            ending.transaction = status
        case .parameterStatus(let name, let value): ending.parameters[name] = value
        case .error(let report): ending.serverError = report
        case .copyIn: isCopyingIn = true
        default: break
        }
    }
}
