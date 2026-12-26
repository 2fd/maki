import DBAgent
import DBDrivers
import Observation

/// Attends `makisql` while the app runs, with or without windows.
@MainActor @Observable
final class AgentService {
    private enum State: Equatable {
        case stopped, starting, running
        case failed(String)
    }

    private var state = State.stopped
    @ObservationIgnored let server: AgentServer
    @ObservationIgnored private let socketPath: String

    init(broker: AgentBroker, socketPath: String) {
        // LITE-3: `makisql` can send the file of a database that is open here.
        server = AgentServer(broker: broker, isOpenDatabase: SessionFactory.isOpenDatabase)
        self.socketPath = socketPath
    }

    /// Why agents cannot connect. `nil` when nothing is wrong.
    var problem: String? { if case .failed(let reason) = state { reason } else { nil } }

    /// Also tries again after a failure.
    func start() async {
        guard state != .starting, state != .running else { return }
        state = .starting
        do {
            try await server.start(at: socketPath)
            state = .running
        } catch { state = .failed(error.localizedDescription) }
    }

    /// Cancels the requests and waits until they ended, but not for one that does not want to.
    func stop(within limit: Duration) async {
        await wait(atMost: limit) { [server] in await server.stop() }
        state = .stopped
    }
}
