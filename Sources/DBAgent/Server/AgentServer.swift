import DBCore
import Darwin
import Foundation
import System

/// Listens on the agent socket and gives each client to the broker (SEC-1, SEC-4).
///
/// A client says hello, sends one request and stays connected until the reply. If it leaves earlier, its request is cancelled.
public actor AgentServer {
    public struct Limits: Sendable, Hashable {
        /// Clients beyond this number take the place of one that has not sent its request yet, or get an error at once.
        public var clients: Int
        /// Clients of one process, so that a faulty one does not leave the others out. `makisql` uses a process for each request.
        public var clientsPerProcess: Int
        /// For the whole request to arrive, so that idle clients do not take the place of others.
        public var request: Duration
        /// For the client to read each message.
        public var reply: Duration
        public init(clients: Int = 32, clientsPerProcess: Int = 8, request: Duration = .seconds(10), reply: Duration = .seconds(30)) {
            self.clients = clients
            self.clientsPerProcess = clientsPerProcess
            self.request = request
            self.reply = reply
        }
    }

    private struct Client {
        enum Phase {
            /// Its request has not arrived yet.
            case arriving
            case attended
            /// Another client has its place. It is about to go away.
            case replaced
        }
        let process: Int32?
        let work: Task<Void, Never>
        var phase = Phase.arriving
    }

    private let broker: AgentBroker
    private let inspector: any PeerInspecting
    private let limits: Limits
    /// By order of arrival.
    private var clients: [Int: Client] = [:]
    private var arrivals = 0
    private var acceptLoop: Task<Void, Never>?

    /// - Parameter isOpenDatabase: whether a session of this process has that very file open. The files that clients send stay open meanwhile, because
    ///   closing them would take away the locks of the session. It is for the whole process, and for `OpenDatabases.close` too.
    public init(broker: AgentBroker, inspector: any PeerInspecting = PeerInspector(), limits: Limits = Limits(), isOpenDatabase: (@Sendable (FileDescriptor) -> Bool)? = nil) {
        if let isOpenDatabase { OpenDatabases.use(isOpenDatabase) }
        self.broker = broker
        self.inspector = inspector
        self.limits = limits
    }

    /// Throws `AgentServerError`.
    public func start(at path: String = AppIdentity.agentSocketPath) async throws {
        precondition(acceptLoop == nil, "the server was already started")
        broker.removeLeftovers()
        let listener = try await ListeningSocket.open(at: path)
        accept(on: listener.descriptor, keeping: listener)
    }

    /// Cancels every request and returns when all of them ended.
    public func stop() async {
        acceptLoop?.cancel()
        await acceptLoop?.value
        acceptLoop = nil
        for client in clients.values { client.work.cancel() }
        for client in clients.values { await client.work.value }
    }

    /// Attends a client that is already connected. Takes ownership of the descriptor.
    func serve(_ descriptor: Int32) {
        let channel = FrameChannel(owning: descriptor)
        let process = inspector.process(of: descriptor)
        if let refusal = makePlace(for: process) { return Self.turnAway(channel, refusal) }
        arrivals += 1
        let number = arrivals
        clients[number] = Client(process: process, work: Task {
            await attend(channel, number)
            clients[number] = nil
        })
    }

    /// Returns why there is no place for one more client of `process`, or `nil` when there is one.
    private func makePlace(for process: Int32?) -> AgentError? {
        let present = clients.filter { $0.value.phase != .replaced }
        if let process, present.values.count(where: { $0.process == process }) >= limits.clientsPerProcess {
            return AgentError(.tooManyClients, "This process already has \(limits.clientsPerProcess) requests open. Wait for one of them to end.")
        }
        guard present.count >= limits.clients else { return nil }
        // Whoever has sent nothing gives its place away, the oldest one first. The replaced ones still have a descriptor, so they have
        // a limit too.
        guard clients.count < limits.clients * 2, let oldest = present.filter({ $0.value.phase == .arriving }).keys.min() else { return Self.isFull }
        clients[oldest]?.phase = .replaced
        clients[oldest]?.work.cancel()
        return nil
    }

    private static let isFull = AgentError(.tooManyClients, "\(AppIdentity.appName) is attending too many clients. Try again later.")

    /// Does not wait for the client to read it.
    private static func turnAway(_ channel: FrameChannel, _ error: AgentError) {
        if let message = try? WireCoding.encode(ServerMessage.error(error)) { channel.sendWithoutWaiting(message) }
    }

    /// Returns false if another client has its place. From here on nobody can take it.
    private func keepPlace(_ number: Int) -> Bool {
        guard clients[number]?.phase != .replaced else { return false }
        clients[number]?.phase = .attended
        return true
    }

    /// `owner` lives as long as the loop, and closes the descriptor afterwards.
    func accept(on descriptor: Int32, keeping owner: (any Sendable)? = nil) {
        acceptLoop = Task {
            while !Task.isCancelled {
                let client = Darwin.accept(descriptor, nil, nil)
                if client >= 0 {
                    serve(client)
                } else if errno == EAGAIN {
                    try? await SocketDescriptor.wait(for: .read, on: descriptor)
                } else if errno != EINTR, errno != ECONNABORTED {
                    // Out of descriptors, most likely. The socket stays readable, so without a pause this would spin.
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            withExtendedLifetime(owner) {}
        }
    }

    // MARK: One client

    private nonisolated func attend(_ channel: FrameChannel, _ number: Int) async {
        guard let peer = inspector.identify(channel.descriptor) else { return }
        let request: Result<(AgentRequest, RequestFile?), any Error>
        do {
            request = .success(try await withDeadline(limits.request) { try await Self.receiveRequest(on: channel) })
        } catch { request = .failure(error) }
        guard await keepPlace(number) else { return Self.turnAway(channel, Self.isFull) }

        let message: ServerMessage?
        do {
            let (request, file) = try request.get()
            message = await reply(to: request, with: file, from: peer, on: channel)
        } catch let error as AgentError {
            message = .error(error)
        } catch ChannelError.messageTooLarge {
            message = .error(AgentError(.messageTooLarge, "The request is larger than \(FrameChannel.maximumFrame / 1024 / 1024) MB."))
        } catch is DeadlineExceeded {
            message = .error(AgentError(.malformedRequest, "The request took too long to arrive."))
        } catch {
            message = nil
        }
        if let message { try? await send(message, on: channel) }
    }

    private static func receiveRequest(on channel: FrameChannel) async throws -> (AgentRequest, RequestFile?) {
        guard case .hello(let version) = try WireCoding.decode(ClientMessage.self, from: try await channel.receive()) else {
            throw AgentError(.malformedRequest, "The first message must be hello.")
        }
        guard version == wireVersion else {
            throw AgentError(.unsupportedProtocol, version < wireVersion ? "This command line tool is older than \(AppIdentity.appName). Update it."
                : "\(AppIdentity.appName) is older than this command line tool. Update the app.")
        }
        try await channel.send(try WireCoding.encode(ServerMessage.hello(version: wireVersion)))
        let frame = try await channel.receiveFrame()
        guard case .request(let request) = try WireCoding.decode(ClientMessage.self, from: frame.body) else {
            throw AgentError(.malformedRequest, "The request is missing.")
        }
        guard case .run(let job) = request, let use = job.operation.fileUse else {
            guard frame.fileCount == 0 else { throw AgentError(.malformedRequest, "This request cannot come with an open file.") }
            return (request, nil)
        }
        guard frame.fileCount == 1, let file = frame.file else {
            throw AgentError(.malformedRequest, "This request must come with one open file, and it has \(frame.fileCount).")
        }
        return (request, try await RequestFile(file, for: use))
    }

    /// `nil` when the client left before the end.
    private nonisolated func reply(to request: AgentRequest, with file: RequestFile?, from peer: PeerIdentity, on channel: FrameChannel) async -> ServerMessage? {
        await withTaskGroup(of: ServerMessage?.self) { group in
            group.addTask {
                await channel.waitForEnd()
                return nil
            }
            group.addTask { [self] in
                do throws(AgentError) {
                    return .reply(try await broker.handle(request, with: file, from: peer) { try await self.send(.progress($0, limit: $1), on: channel) })
                } catch {
                    return .error(error)
                }
            }
            let first = await group.next() ?? nil
            // It may be listening still, to know if its request started. Closing this side before anything is cancelled means that it hears the
            // end only after everything that was said, and that nothing starts later without its knowledge.
            if first == nil { channel.finishSending() }
            // When the client left this cancels its request, and the group waits until the broker wrote it down.
            group.cancelAll()
            return first
        }
    }

    private nonisolated func send(_ message: ServerMessage, on channel: FrameChannel) async throws {
        let data: Data
        do { data = try WireCoding.encode(message) } catch {
            data = try WireCoding.encode(ServerMessage.error(AgentError(.internalError, "The reply could not be written.")))
        }
        try await withDeadline(limits.reply) { try await channel.send(data) }
    }
}
