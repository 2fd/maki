import DBCore
import System

/// Sends a request to the app, and opens it first if it is closed (CLI-5).
struct AppCaller: Sendable {
    var client = AgentClient()
    /// Opens the app without taking the focus from the user, and tells if it could.
    var openApp: @Sendable () async -> Bool = { await AppLauncher.run("/usr/bin/open", ["-g", "-b", AppIdentity.bundleIdentifier]) }
    var openLimit = Duration.seconds(10)

    /// Only `app_not_running` is tried again: it means that nothing was sent.
    func perform(_ request: AgentRequest, with file: FileDescriptor? = nil, opensApp: Bool = true, say: @Sendable (String) -> Void = { _ in },
                 onProgress: @escaping AgentClient.ProgressHandler) async throws -> AgentReply {
        let app = AppIdentity.appName
        do { return try await client.perform(request, with: file, onProgress: onProgress) } catch let error as AgentError {
            guard opensApp, error.code == .appNotRunning else { throw error }
        }
        say("Opening \(app)…")
        let deadline = ContinuousClock.now + openLimit
        let isOpen = try await withDeadline(openLimit) { await openApp() }
        try Task.checkCancellation()
        guard isOpen else { throw AgentError(.appNotRunning, "\(app) is not running and could not be opened. Open it and try again.") }
        while true {
            do { return try await client.perform(request, with: file, onProgress: onProgress) } catch let error as AgentError {
                guard error.code == .appNotRunning else { throw error }
            }
            guard ContinuousClock.now < deadline else {
                throw AgentError(.appNotRunning, "\(app) was opened but it does not answer yet. Try again when it is ready.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
