import DBCore
import Foundation
import Synchronization
import System

/// A run of `pg_dump` or `pg_restore` over the connection of a session.
struct ToolJob: Sendable {
    var tool: PostgresTools.Installed
    /// What to do. Where to connect is added later.
    var arguments: [String]
    var input: FileDescriptor?
    var output: FileDescriptor?
    /// For a restore.
    var rules: ToolRequests.RestoreRules?
    /// Called a few times per second, with the rows copied until then.
    var progress: @Sendable (ToolLog, _ rows: Int) -> Void

    init(tool: PostgresTools.Installed, arguments: [String], input: FileDescriptor? = nil, output: FileDescriptor? = nil,
         rules: ToolRequests.RestoreRules? = nil, progress: @escaping @Sendable (ToolLog, _ rows: Int) -> Void) {
        self.tool = tool
        self.arguments = arguments
        self.input = input
        self.output = output
        self.rules = rules
        self.progress = progress
    }
}

extension PostgresSession {
    private static let progressInterval = Duration.milliseconds(200)

    /// Lends the connection to the tool until it ends. Throws only if it did not start, or the user interrupted it.
    func run(_ job: ToolJob, on connection: PostgresConnection) async throws -> (ToolLog, PostgresToolBridge.Ending) {
        try throwIfInterrupted()
        let listener = try tools.listen()
        let log = SharedLog()
        let request = cancelRequest(for: connection)
        let link = PostgresToolBridge.Link(stream: connection.stream, parameters: connection.parameters, unread: connection.takeUnread()) { await request?.send() }
        let bridge = PostgresToolBridge(listener: listener, link: link, rules: job.rules)
        let process: ToolProcess
        do {
            // The user is not the real one, which nobody needs to know (DMP-5).
            process = try ToolProcess(job.tool.path, job.arguments + [
                "--verbose", "--no-password", "--host=\(listener.host)", "--port=\(listener.port)", "--username=database",
                "--dbname=\(Self.connectionString(database: currentDatabase ?? ""))",
            ], input: job.input, output: job.output.map { .file($0) } ?? .ignored) { log.add($0) }
        } catch {
            listener.close()
            connection.abandonTransaction()
            throw error
        }
        let ticker = Task.detached {
            while !Task.isCancelled {
                job.progress(log.value, bridge.rows)
                try? await Task.sleep(for: Self.progressInterval)
            }
        }
        let ending: PostgresToolBridge.Ending
        do {
            ending = try await work { await bridge.attend(process) }
        } catch {
            // Until it is gone, it can write in the file of the caller.
            process.stop()
            _ = await process.finish()
            listener.close()
            ticker.cancel()
            await ticker.value
            connection.abandonTransaction()
            throw error
        }
        // It looks at the files of the caller, who can close them after this.
        ticker.cancel()
        await ticker.value
        log.finish()
        if ending.isInStep {
            connection.resume(ending.transaction, changed: ending.parameters)
            await reset(connection)
        } else {
            connection.abandonTransaction()
        }
        // The changes that the server confirmed are not undone by a late cancellation.
        if ending.commit != .confirmed || job.rules == nil { try throwIfInterrupted() }
        return (log.value, ending)
    }

    /// The name alone would be read as a connection string if it looked like one, and could take the tool to another server.
    static func connectionString(database: String) -> String {
        "dbname='\(database.replacing("\\", with: "\\\\").replacing("'", with: "\\'"))'"
    }

    // MARK: Failures

    /// Why the tool did not end well.
    /// - Parameter source: For a restore.
    func failure(of job: ToolJob, _ log: ToolLog, _ ending: PostgresToolBridge.Ending, from source: DumpInspection? = nil) -> DBError {
        let result = source == nil ? "" : ending.commit == .early
            ? " Part of the archive may have been restored, because it ends the transaction by itself." : " Nothing was restored."
        if let refusal = ending.refusal { return .unsupported(refusal.localizedDescription + result) }
        if source != nil, ending.commit == .unanswered, ending.linkError != nil {
            return .outcomeUnknown("The connection dropped before the server confirmed the restore. Either everything was restored, or nothing.")
        }
        if let report = ending.serverError, report.isFatal || ending.linkError == nil {
            var error = report.error { _ in nil }
            let context = (log.failure ?? "").split(separator: "\n").map(String.init).filter { !$0.contains(error.message.forDisplay(limit: 200)) }
            let details = [error.detail].compactMap { $0 } + context + [log.failedEntry.map { "It was restoring \($0)." }].compactMap { $0 }
            error.detail = details.isEmpty ? nil : details.joined(separator: "\n")
            error.message = error.message.asSentence + result
            error.hint = error.hint ?? source.flatMap(hint) ?? proxyHint
            return .server(error)
        }
        guard ending.wasServed || !ending.exit.isClean else {
            return .connection("""
                \(job.tool.name) said that it had finished, but it never connected to \(AppIdentity.appName), so another program may have taken the place of the \
                database.\(result)
                """)
        }
        if let error = ending.linkError { return .connection(error.localizedDescription.asSentence + result) }
        guard let reason = log.failure else {
            guard !ending.exit.isClean else { return .server(ServerError(message: "\(job.tool.name) finished, but the server did not confirm the restore.\(result)")) }
            let end = ending.exit.wasKilled ? "was stopped by the signal \(ending.exit.code)" : "ended with status \(ending.exit.code)"
            return .server(ServerError(message: "\(job.tool.name) \(end) and gave no reason.\(result)"))
        }
        if reason.contains("No space left on device") { return .file("There is not enough space on the disk.") }
        if let newer = PostgresArchive.newerFormat(reason, job.tool) { return newer }
        return .server(ServerError(message: "\(job.tool.name) failed: \(reason.asSentence)\(result)", hint: proxyHint))
    }

    /// It keeps one session of the server for a tool like this, but it has rules of its own.
    private var proxyHint: String? {
        connection?.route.service.isRDSProxy == true ? "The connection goes through RDS Proxy. For dumps and restores, use the endpoint of the database itself." : nil
    }

    /// An older server may not know what a newer one writes.
    func hint(about source: DumpInspection) -> String? {
        guard let words = source.source?.split(separator: " "), words.count == 2, words[0] == "PostgreSQL", let origin = PostgresRelease(words[1]),
              let release = connection?.release, origin > release else { return nil }
        return "The dump comes from PostgreSQL \(origin), which is newer than this server (\(release))."
    }
}

/// Written by the tool, and read to show the progress.
private final class SharedLog: Sendable {
    private let log = Mutex(ToolLog())
    var value: ToolLog { log.withLock { $0 } }
    func add(_ data: Data) { log.withLock { $0.add(data) } }
    func finish() { log.withLock { $0.finish() } }
}

extension PostgresTools.Installed {
    var name: String { String(path.split(separator: "/").last ?? "") }
}

extension String {
    /// Ready for another sentence after it.
    var asSentence: String {
        let text = trimmingCharacters(in: .whitespacesAndNewlines)
        return text.last.map { ".!?…:".contains($0) } == true ? text : text + "."
    }
}
