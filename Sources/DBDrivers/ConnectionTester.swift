import DBCore
import DBNet

/// The Test button of the connection form (CON-6).
public struct ConnectionTester: Sendable {
    public struct Report: Sendable, Hashable {
        public let server: ServerInfo
        /// Until the session was ready to use, tunnel and login included.
        public let duration: Duration
    }

    private let sessions: any SessionProviding
    private let timeout: Duration

    /// - Parameter timeout: For the whole test. Each step has a shorter limit of its own, with an error that names the step.
    public init(_ sessions: any SessionProviding, timeout: Duration = .seconds(60)) {
        self.sessions = sessions
        self.timeout = timeout
    }

    /// Connects in the same way as a window of this connection would, and disconnects.
    /// - Throws: `DBError`, with the reason that the server gave.
    public func test(_ config: ConnectionConfig) async throws -> Report {
        let started = ContinuousClock.now
        let purpose = SessionPurpose.interactive(readOnly: config.safeMode == .readOnly)
        let session = try await withTimeout(timeout, Self.timeoutMessage(config)) { [sessions] in
            try await sessions.openSession(for: config, purpose: purpose)
        }
        let report = Report(server: await session.serverInfo, duration: started.duration(to: .now))
        await session.close()
        return report
    }

    private static func timeoutMessage(_ config: ConnectionConfig) -> String {
        "The connection was not ready in time. "
            + (config.ssh.map { "Check that the SSH host “\($0.host)” and the database server answer." } ?? "Check that the server answers.")
    }
}
