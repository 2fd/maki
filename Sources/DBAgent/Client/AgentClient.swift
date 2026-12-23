import DBCore
import Darwin
import Foundation
import System

/// The side of the command line tool: one request, one reply.
///
/// `perform` throws `AgentError`, or `CancellationError` when its task is cancelled and the request changed nothing. Cancelling ends only
/// the sending side of the connection, and the app takes that as the requester leaving: it closes the approval window, or stops the
/// statement. What it had said until then still arrives, so an approval that crossed with the cancellation is not lost, and a reply counts.
public struct AgentClient: Sendable {
    public typealias ProgressHandler = @Sendable (AgentProgress) -> Void

    /// The app has this long for its first message. It may be reading the Keychain.
    private static let firstMessage = Duration.seconds(60)
    /// Added to the limits that the app announces, for what it does between two steps.
    private static let grace = Duration.seconds(45)

    private let connect: @Sendable () throws -> Int32
    /// For the app to notice that the requester left. It closes at once, unless it hangs.
    private let farewell: Duration

    public init(socketPath: String = AppIdentity.agentSocketPath) {
        self.init { try Self.open(socketPath) }
    }

    /// - Parameter connect: Returns a connected stream socket, which the client closes.
    init(farewell: Duration = .seconds(5), connect: @escaping @Sendable () throws -> Int32) {
        self.farewell = farewell
        self.connect = connect
    }

    /// How far a request got, as its requester knows it.
    private enum Stage { case unsent, sent, started }

    private enum Ending {
        case reply(Result<AgentReply, AgentError>)
        /// - Parameter isClosed: false when the app may still go on with the request.
        case silence(Stage, isClosed: Bool)
    }

    /// - Parameter file: for a dump or a restore, and only for them. The app gets a descriptor of its own, and this one stays open.
    public func perform(_ request: AgentRequest, with file: FileDescriptor? = nil, onProgress: @escaping ProgressHandler = { _ in }) async throws -> AgentReply {
        let message = try WireCoding.encode(ClientMessage.request(request))
        guard message.count <= FrameChannel.maximumFrame else {
            throw AgentError(.messageTooLarge, "The request is larger than \(FrameChannel.maximumFrame / 1024 / 1024) MB.")
        }
        let channel = FrameChannel(owning: try connect())
        let conversation = Task { await Self.converse(message, with: file, on: channel, onProgress: onProgress) }
        let ending = await withTaskCancellationHandler { await conversation.value } onCancel: {
            channel.finishSending()
            Task {
                try? await Task.sleep(for: farewell)
                conversation.cancel()
            }
        }
        switch ending {
        case .reply(let reply): return try reply.get()
        case .silence(let stage, let isClosed): throw Self.explain(stage, isClosed: isClosed, wasCancelled: Task.isCancelled, request)
        }
    }

    /// Why there is no reply.
    private static func explain(_ stage: Stage, isClosed: Bool, wasCancelled: Bool, _ request: AgentRequest) -> any Error {
        let app = AppIdentity.appName
        let mayHaveRun = stage == .started || (wasCancelled && stage == .sent && !isClosed)
        guard mayHaveRun, case .run(let job) = request else {
            return wasCancelled ? CancellationError() : AgentError(.appUnreachable, "\(app) stopped answering. Nothing was run.")
        }
        let noun = job.operation.noun
        guard job.operation.canChangeData else {
            return wasCancelled ? CancellationError() : AgentError(.appUnreachable, "\(app) stopped answering while the \(noun) was running. It is not complete.")
        }
        let cause = !wasCancelled ? "\(app) stopped answering while the \(noun) was running. It"
            : stage == .started ? "Stopped after the approval. The \(noun)" : "\(app) did not confirm that it stopped. The \(noun)"
        return AgentError(.outcomeUnknown, "\(cause) may have run. Check before you repeat it.")
    }

    private static func converse(_ request: Data, with file: FileDescriptor?, on channel: FrameChannel, onProgress: ProgressHandler) async -> Ending {
        var stage = Stage.unsent
        do {
            return .reply(.success(try await exchange(request, with: file, on: channel, onProgress: onProgress, &stage)))
        } catch let error as AgentError {
            return .reply(.failure(error))
        } catch ChannelError.disconnected {
            return .silence(stage, isClosed: true)
        } catch {
            return .silence(stage, isClosed: false)
        }
    }

    private static func exchange(_ request: Data, with file: FileDescriptor?, on channel: FrameChannel, onProgress: ProgressHandler, _ stage: inout Stage) async throws -> AgentReply {
        do {
            try await withDeadline(firstMessage) { try await channel.send(try WireCoding.encode(ClientMessage.hello(version: wireVersion))) }
        } catch ChannelError.disconnected {
            // The app closes without reading when it has too many clients, and leaves the reason behind.
        }
        guard case .hello = try await next(on: channel, within: firstMessage) else { throw ChannelError.disconnected }
        try await withDeadline(firstMessage) { try await channel.send(request, with: file) }
        stage = .sent

        var limit = firstMessage
        while true {
            switch try await next(on: channel, within: limit) {
            case .progress(let step, let stepLimit):
                switch step {
                case .running, .transferring: stage = .started
                case .readingFile, .waitingForUnlock, .waitingForApproval, .estimating, .connecting: break
                }
                limit = stepLimit + grace
                onProgress(step)
            case .reply(let reply): return reply
            case .hello, .error: throw ChannelError.disconnected
            }
        }
    }

    /// The next message, unless it is an error of the app, which is thrown.
    private static func next(on channel: FrameChannel, within limit: Duration) async throws -> ServerMessage {
        // While the Mac sleeps the app does not answer either.
        let data = try await withDeadline(limit, clock: .suspending) { try await channel.receive() }
        // Not the fault of the request, which is what a decoding error means on the other side.
        guard let message = try? WireCoding.decode(ServerMessage.self, from: data) else { throw ChannelError.disconnected }
        if case .error(let error) = message { throw error }
        return message
    }

    private static func open(_ path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0, SocketAddress.connect(descriptor, to: path) == 0 else {
            let code = errno
            if descriptor >= 0 { close(descriptor) }
            switch code {
            case ENOENT, ECONNREFUSED:
                throw AgentError(.appNotRunning, "\(AppIdentity.appName) is not running.")
            case EPERM, EACCES:
                throw AgentError(.appUnreachable, """
                    This process is not allowed to talk to \(AppIdentity.appName). If it runs in a sandbox, allow the socket “\(path)”. \
                    In Claude Code that is “sandbox.network.allowUnixSockets”, in ~/.claude/settings.json.
                    """)
            default:
                throw AgentError(.appUnreachable, "Could not reach \(AppIdentity.appName): \(String(cString: strerror(code))).")
            }
        }
        // The credentials of a statement must not reach a socket that somebody else put there.
        var user = uid_t.max, group = gid_t.max
        guard getpeereid(descriptor, &user, &group) == 0, user == geteuid() else {
            close(descriptor)
            throw AgentError(.appUnreachable, "The socket of \(AppIdentity.appName) belongs to another user.")
        }
        return descriptor
    }
}
