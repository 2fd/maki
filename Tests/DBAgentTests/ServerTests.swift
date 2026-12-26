import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// Clients that do not behave, and many at once.
struct ServerTests {
    /// A client that speaks the protocol by hand.
    struct RawClient {
        let channel: FrameChannel

        init(_ harness: Harness) async {
            let (near, far) = connectedPair()
            await harness.server.serve(far)
            channel = FrameChannel(owning: near)
        }

        func send(_ json: String) async throws { try await channel.send(Data(json.utf8)) }
        func receive() async throws -> ServerMessage {
            try await withDeadline(.seconds(10)) { try WireCoding.decode(ServerMessage.self, from: try await channel.receive()) }
        }
        func greet() async throws {
            try await send(#"{"type":"hello","version":5}"#)
            guard case .hello(version: 5) = try await receive() else { throw NeverHappened(description: "The server did not greet") }
        }
        func error() async throws -> AgentError {
            guard case .error(let error) = try await receive() else { throw NeverHappened(description: "It is not an error") }
            return error
        }
        func expectClosed(sourceLocation: SourceLocation = #_sourceLocation) async {
            await #expect(throws: ChannelError.disconnected, sourceLocation: sourceLocation) {
                try await withDeadline(.seconds(10)) { try await channel.receive() }
            }
        }
    }

    @Test(arguments: ["not json", "{}", #"{"type":"status"}"#, #"{"type":"hello"}"#, #"{"type":"hello","version":"1"}"#])
    func aBadGreetingEndsTheConnection(_ greeting: String) async throws {
        let client = await RawClient(Harness())
        try await client.send(greeting)
        #expect(try await client.error().code == .malformedRequest)
        await client.expectClosed()
    }

    @Test(arguments: [0, 1, wireVersion - 1, wireVersion + 1, Int.max])
    func anotherVersionIsRefusedBeforeTheRequest(_ version: Int) async throws {
        let client = await RawClient(Harness())
        try await client.send(#"{"type":"hello","version":\#(version)}"#)
        let error = try await client.error()
        #expect(error.code == .unsupportedProtocol)
        #expect(error.message.hasSuffix(version < wireVersion ? "Update it." : "Update the app."))
        await client.expectClosed()
    }

    @Test(arguments: ["", "[", #"{"type":"hello","version":5}"#, #"{"type":"query","connection":"shop"}"#, String(repeating: "[", count: 1_000_000)])
    func aBadRequestEndsTheConnection(_ request: String) async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let client = await RawClient(harness)
        try await client.greet()
        try await client.send(request)
        #expect(try await client.error().code == .malformedRequest)
        await client.expectClosed()
        #expect(harness.sessions.opened.isEmpty && harness.authority.window.questions.isEmpty)
    }

    /// SEC-4
    @Test func anOversizedRequestIsRefusedFromItsLength() async throws {
        let client = await RawClient(Harness())
        try await client.greet()
        #expect(write(client.channel.descriptor, [0, 64, 0, 1] as [UInt8], 4) == 4)
        #expect(try await client.error().code == .messageTooLarge)
        await client.expectClosed()
    }

    @Test func theClientRefusesAnOversizedRequestByItself() async throws {
        let harness = Harness()
        let error = await failure { try await harness.query(String(repeating: "x", count: FrameChannel.maximumFrame)) }
        #expect(error?.code == .messageTooLarge)
        #expect(harness.audit.records.isEmpty)
    }

    @Test func aRequestOfAlmostTheLimitWorks() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        let statement = "SELECT '" + String(repeating: "x", count: FrameChannel.maximumFrame - 1_000) + "'"
        _ = try await harness.query(statement)
        #expect(await harness.sessions.opened[0].session.executed.map(\.text) == [statement])
    }

    // MARK: Slow clients

    @Test func aSilentClientLosesItsPlace() async throws {
        let harness = Harness(limits: .init(clientsPerProcess: 1, request: .milliseconds(150)), inspector: StubInspector(process: { 7 }))
        let silent = await RawClient(harness)
        #expect(await failure { try await harness.send(.status) }?.code == .tooManyClients)
        #expect(try await silent.error().message == "The request took too long to arrive.")
        await silent.expectClosed()
        try await eventually("there is a place again") { (try? await harness.send(.status)) == .status(.pending(0)) }
    }

    /// Many processes that connect and send nothing do not leave the others out.
    @Test func aNewClientTakesThePlaceOfTheOldestSilentOne() async throws {
        let harness = Harness()
        var silent: [RawClient] = []
        for _ in 0..<AgentServer.Limits().clients { await silent.append(RawClient(harness)) }
        #expect(try await harness.send(.status) == .status(.pending(0)))
        #expect(try await silent[0].error().code == .tooManyClients)
        await silent[0].expectClosed()
        // The others are still in time.
        try await silent[1].greet()
        try await silent[1].send(#"{"type":"status"}"#)
        guard case .reply(.status(.pending(0))) = try await silent[1].receive() else { throw NeverHappened(description: "It was not attended") }
        await harness.server.stop()
    }

    @Test func whoeverSentItsRequestKeepsItsPlace() async throws {
        let harness = Harness(limits: .init(clients: 2))
        let query = harness.start()
        _ = try await harness.authority.window.question()
        var silent: [RawClient] = []
        for _ in 0..<200 { await silent.append(RawClient(harness)) }
        try await harness.authority.approve()
        #expect(try await query.value.results.count == 1)
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 1)])
        await harness.server.stop()
        // Every one of them got an answer, except the one that had the other place.
        var unanswered = 0
        for client in silent {
            do { #expect(try await client.error().code == .tooManyClients) } catch ChannelError.disconnected { unanswered += 1 }
        }
        #expect(unanswered == 1)
    }

    @Test func oneProcessCannotTakeAllThePlaces() async throws {
        let process = Mutex<Int32>(7)
        let harness = Harness(limits: .init(clientsPerProcess: 3), inspector: StubInspector(process: { process.withLock { $0 } }))
        var silent: [RawClient] = []
        for _ in 0..<3 { await silent.append(RawClient(harness)) }
        let error = try #require(await failure { try await harness.send(.status) })
        #expect(error == AgentError(.tooManyClients, "This process already has 3 requests open. Wait for one of them to end."))
        process.withLock { $0 = 8 }
        #expect(try await harness.send(.status) == .status(.pending(0)))

        process.withLock { $0 = 7 }
        silent.removeFirst()
        try await eventually("there is a place again") { (try? await harness.send(.status)) == .status(.pending(0)) }
        await harness.server.stop()
    }

    /// The limit is for the whole request: a byte now and then does not extend it.
    @Test func aClientThatDripsLosesItsPlace() async throws {
        let harness = Harness(limits: .init(request: .milliseconds(200)))
        let client = await RawClient(harness)
        let started = ContinuousClock.now
        let dripping = Task {
            for byte in [0, 0, 1] + [UInt8](repeating: 32, count: 1_000) {
                guard Darwin.send(client.channel.descriptor, [byte], 1, 0) == 1 else { return }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(try await client.error().code == .malformedRequest)
        #expect(ContinuousClock.now - started < .seconds(5))
        dripping.cancel()
    }

    @Test func aSlowButHonestClientIsAttended() async throws {
        let client = await RawClient(Harness())
        for byte in withUnsafeBytes(of: UInt32(28).bigEndian, Array.init) + Array(#"{"type":"hello","version":5}"#.utf8) {
            #expect(Darwin.send(client.channel.descriptor, [byte], 1, 0) == 1)
            try await Task.sleep(for: .milliseconds(1))
        }
        guard case .hello = try await client.receive() else { throw NeverHappened(description: "The server did not greet") }
    }

    /// It asks for a large reply and never reads it.
    @Test func aClientThatDoesNotReadLosesItsPlace() async throws {
        let harness = Harness(limits: .init(clients: 1, reply: .milliseconds(200)))
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(columns: [ResultColumn(name: "t")], rows: [[.text(String(repeating: "x", count: 3_000_000))]])] }
        let client = await RawClient(harness)
        try await client.greet()
        try await client.send(#"{"type":"query","connection":"shop","statement":"SELECT 1"}"#)
        // Until its request arrives, anybody can take its place.
        try await eventually("it is attended") { !harness.authority.window.questions.isEmpty }
        #expect(await failure { try await harness.send(.status) }?.code == .tooManyClients)
        try await eventually("there is a place again") { (try? await harness.send(.status)) == .status(.pending(0)) }
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 1)])
        #expect(await harness.sessions.opened[0].session.closeCount == 1)
    }

    /// One request for each connection: anything sent after it ends the connection, and the question to the user with it.
    @Test func talkingWhileWaitingCancelsTheRequest() async throws {
        let harness = Harness()
        let client = await RawClient(harness)
        try await client.greet()
        try await client.send(#"{"type":"query","connection":"shop","statement":"SELECT 1"}"#)
        _ = try await harness.authority.window.question()
        try await client.send(#"{"type":"query","connection":"shop","statement":"SELECT 2"}"#)
        try await eventually("the window is closed") { harness.authority.window.cancelledCount == 1 }
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
    }

    // MARK: Many clients

    @Test func manyClientsAtOnce() async throws {
        let harness = Harness(policy: AgentPolicy(maximumQueueLength: 100), limits: .init(clients: 100))
        harness.authority.approveAll()
        harness.sessions.onExecute { text, _ in [ResultSet(columns: [ResultColumn(name: "t")], rows: [[.text(text)]])] }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<100 {
                group.addTask {
                    let statement = "SELECT \(number)"
                    let result = try await harness.query(statement)
                    #expect(result.results[0].rows == [[.text(statement)]])
                }
            }
            try await group.waitForAll()
        }
        #expect(harness.audit.records.count == 100)
        #expect(Set(harness.audit.records.map(\.id)).count == 100)
        #expect(harness.sessions.opened.count == 100)
        for opened in harness.sessions.opened { #expect(await opened.session.closeCount == 1) }
    }

    @Test func clientsOverTheLimitGetAnAnswer() async throws {
        let harness = Harness(limits: .init(clients: 2))
        let waiting = [harness.start(), harness.start()]
        try await eventually("both wait") { await harness.broker.pendingRequests().first { _ in true } == 2 }
        for _ in 0..<20 { #expect(await failure { try await harness.query() }?.code == .tooManyClients) }
        #expect(harness.audit.records.isEmpty)
        for query in waiting { query.cancel() }
        try await harness.expectNothingRan(.denied(.requesterDisconnected), .denied(.requesterDisconnected))
    }

    @Test func stoppingEndsEveryRequestAndLogsThem() async throws {
        let harness = Harness()
        let queries = (0..<3).map { _ in harness.start() }
        try await eventually("all wait") { (try? await harness.send(.status)) == .status(.pending(3)) }
        await harness.server.stop()
        #expect(harness.audit.records.map(\.outcome) == [.denied(.requesterDisconnected), .denied(.requesterDisconnected), .denied(.requesterDisconnected)])
        #expect(harness.sessions.opened.isEmpty)
        for query in queries {
            let code = await failure { try await query.value }?.code
            #expect(code == .appUnreachable || code == .requesterDisconnected)
        }
    }

    // MARK: The other end

    /// SEC-1
    @Test func aPeerThatCannotBeIdentifiedIsNotAttended() async throws {
        let harness = Harness(inspector: StubInspector(identity: nil))
        let client = await RawClient(harness)
        await client.expectClosed()
        #expect(await failure { try await harness.send(.status) }?.code == .appUnreachable)
    }

    /// Answers like the app until the request arrives, and then does what the test says.
    private func perform(_ messages: [ServerMessage]) async -> AgentError? {
        let client = AgentClient {
            let (near, far) = connectedPair()
            _ = Task {
                let channel = FrameChannel(owning: far)
                _ = try await channel.receive()
                try await channel.send(try WireCoding.encode(ServerMessage.hello(version: 5)))
                _ = try await channel.receive()
                for message in messages { try await channel.send(try WireCoding.encode(message)) }
            }
            return near
        }
        return await failure { try await client.perform(.run(AgentJob(connection: "a", operation: .query(statement: "DELETE FROM t")))) }
    }

    /// CLI-4: the difference between `5` and `7`.
    @Test func theClientKnowsIfTheStatementMayHaveRun() async throws {
        #expect(await perform([])?.code == .appUnreachable)
        #expect(await perform([.progress(.waitingForApproval, limit: .seconds(5))])?.code == .appUnreachable)
        #expect(await perform([.progress(.connecting, limit: .seconds(5))])?.code == .appUnreachable)
        #expect(await perform([.progress(.connecting, limit: .seconds(5)), .progress(.running, limit: .seconds(5))])?.code == .outcomeUnknown)
        #expect(await perform([.hello(version: 5)])?.code == .appUnreachable)
        #expect(await perform([.progress(.running, limit: .seconds(5)), .hello(version: 5)])?.code == .outcomeUnknown)
        #expect(await perform([.error(AgentError(.denied, "no"))]) == AgentError(.denied, "no"))
    }

    /// The same when the requester leaves. What the app said before it noticed decides, and a reply that crossed counts.
    @Test func leavingDoesNotLoseWhatTheAppSaid() async throws {
        let waiting = ServerMessage.progress(.waitingForApproval, limit: .seconds(5)), connecting = ServerMessage.progress(.connecting, limit: .seconds(5)), running = ServerMessage.progress(.running, limit: .seconds(5))
        let result = AgentReply.result(AgentResult(results: []))
        func leave(_ late: [ServerMessage], closes: Bool = true, _ operation: AgentJob.Operation = .query(statement: "DELETE FROM t")) async -> Result<AgentReply, any Error> {
            let client = AgentClient.ofAnApp(says: [waiting], onceItLeaves: late, closes: closes, farewell: closes ? .seconds(10) : .milliseconds(200)), isWaiting = Mutex(false)
            let request = Task { try await client.perform(.run(AgentJob(connection: "a", operation: operation))) { _ in isWaiting.withLock { $0 = true } } }
            try? await eventually("it waits") { isWaiting.withLock { $0 } }
            request.cancel()
            return await request.result
        }
        func code(_ result: Result<AgentReply, any Error>) -> AgentErrorCode? { if case .failure(let error) = result { (error as? AgentError)?.code } else { nil } }
        func isCancellation(_ result: Result<AgentReply, any Error>) -> Bool { if case .failure(is CancellationError) = result { true } else { false } }

        #expect(isCancellation(await leave([])))
        #expect(isCancellation(await leave([connecting])))
        #expect(code(await leave([connecting, running])) == .outcomeUnknown)
        #expect(try await leave([connecting, running, .reply(result)]).get() == result)
        #expect(code(await leave([.error(AgentError(.expired, "no"))])) == .expired)
        // An app that hangs may go on later with what it had.
        #expect(code(await leave([], closes: false)) == .outcomeUnknown)
        // Whoever leaves deletes the file, so there is nothing to look at.
        #expect(isCancellation(await leave([running], .dump())))
        #expect(isCancellation(await leave([], closes: false, .dump())))
    }

    /// Whatever the moment, whoever leaves knows if the statement was sent.
    @Test func leavingAtAnyMomentIsHonest() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)], policy: AgentPolicy(approvalTimeout: 20, maximumQueueLength: 1_000), limits: .init(clients: 1_000)), unheard = Recorder<String>()
        harness.authority.approveAll()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<300 {
                group.addTask {
                    let statement = "DELETE FROM t WHERE id = \(number)", query = harness.start(statement)
                    try await Task.sleep(for: .microseconds(Int.random(in: 0..<20_000)))
                    query.cancel()
                    if case .failure(is CancellationError) = await query.result { unheard.add(statement) }
                }
            }
            try await group.waitForAll()
        }
        await harness.server.stop()
        var executed: Set<String> = []
        for opened in harness.sessions.opened { executed.formUnion(await opened.session.executed.map(\.text)) }
        #expect(executed.isDisjoint(with: unheard.values), "They ran, and whoever sent them believes that they did not")
    }

    /// It hears the end at once, although the server of the database takes its time to stop.
    @Test func whoeverLeavesAndListensHearsTheEnd() async throws {
        let harness = Harness(), mayStop = Mutex(false)
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in
            await Task { try? await eventually("it may stop") { mayStop.withLock { $0 } } }.value
            throw DBError.cancelled
        }
        let client = await RawClient(harness)
        try await client.greet()
        try await client.send(#"{"type":"query","connection":"shop","statement":"SELECT 1"}"#)
        for _ in 0..<3 { guard case .progress = try await client.receive() else { throw NeverHappened(description: "It is not running") } }
        client.channel.finishSending()
        await #expect(throws: ChannelError.disconnected) { try await withDeadline(.seconds(5)) { try await client.channel.receive() } }
        #expect(harness.audit.records.map(\.outcome) == [.running])
        mayStop.withLock { $0 = true }
        try await eventually("it is logged") { harness.audit.records.contains { $0.outcome != .running } }
    }

    @Test func theClientSaysWhenTheAppIsNotRunning() async throws {
        let error = await failure { try await AgentClient(socketPath: "/nonexistent/agent.sock").perform(.status) }
        #expect(error?.code == .appNotRunning)
        let long = await failure { try await AgentClient(socketPath: "/" + String(repeating: "x", count: 200)).perform(.status) }
        #expect(long?.code == .appUnreachable)
    }

    /// The accept loop, over TCP because sandboxes may not allow Unix sockets.
    @Test func attendsWhoeverConnects() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, SOMAXCONN) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        try #require(isListening)
        SocketDescriptor.configure(listener)
        let harness = Harness(), server = address
        await harness.server.accept(on: listener)
        let client = AgentClient {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            var address = server
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard result == 0 else { throw NeverHappened(description: "It could not connect: \(errno)") }
            return descriptor
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    let reply = try await client.perform(.status)
                    #expect(reply == .status(.pending(0)))
                }
            }
            try await group.waitForAll()
        }
        await harness.server.stop()
        close(listener)
        await #expect(throws: NeverHappened.self) { try await client.perform(.status) }
    }
}
