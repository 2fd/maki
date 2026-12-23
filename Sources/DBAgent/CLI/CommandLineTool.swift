import DBCore
import Darwin
import Foundation
import Synchronization
import System

/// The whole command line tool. `main.swift` only passes the arguments and the exit code.
public struct CommandLineTool: Sendable {
    /// What is outside of the process. Tests replace it.
    struct Surroundings: Sendable {
        var client = AgentClient()
        /// Opens the app without taking the focus from the user, and tells if it could (CLI-5).
        var openApp: @Sendable () async -> Bool = { await AppLauncher.run("/usr/bin/open", ["-g", "-b", AppIdentity.bundleIdentifier]) }
        var openLimit = Duration.seconds(10)
        var home = URL.homeDirectory
        var standardInput = STDIN_FILENO
        var standardOutput = STDOUT_FILENO
        var standardError = STDERR_FILENO
        var isTerminal = isatty(STDOUT_FILENO) == 1
        /// The standard error, where a line can be written over another one.
        var isStatusTerminal = isatty(STDERR_FILENO) == 1 && ProcessInfo.processInfo.environment["TERM"] != "dumb"
        /// The last one is for a terminal that closes.
        var signals = [SIGINT, SIGTERM, SIGHUP]
        /// Puts a file on the disk, or says why it could not.
        var synchronize: @Sendable (Int32) -> SystemError? = { fsync($0) == 0 ? nil : SystemError(code: errno) }
    }

    private let surroundings: Surroundings
    private let status: StatusOutput

    public init() { self.init(Surroundings()) }

    init(_ surroundings: Surroundings) {
        self.surroundings = surroundings
        status = StatusOutput(surroundings.standardError, isTerminal: surroundings.isStatusTerminal)
    }

    /// - Parameter arguments: Without the name of the program.
    /// - Returns: The exit code.
    public func run(_ arguments: [String]) async -> Int32 {
        let usual: OutputFormat = surroundings.isTerminal ? .table : .json
        let invocation: Invocation
        do { invocation = try ArgumentParser.parse(arguments) } catch { return end(with: Failure(error), as: error.format ?? usual) }
        let format = invocation.format ?? usual
        do {
            try await perform(invocation.action, as: format)
            return 0
        } catch {
            return end(with: error, as: format)
        }
    }

    private func perform(_ action: Invocation.Action, as format: OutputFormat) async throws(Failure) {
        switch action {
        case .help(let command): try write(HelpText.text(for: command))
        case .version: try write("\(AppIdentity.cliName) \(AppIdentity.version)\n")
        case .guide: try write(AgentSkill.guide)
        case .skill: try write(AgentSkill.text)
        case .installSkill(let options): try installSkill(options)
        case .status:
            // Asking how the app is must not change it.
            try await ask(.status, opensApp: false) { reply in
                guard case .status(let status) = reply else { return nil }
                return try Rendering(status, as: format)
            }
        case .connections:
            try await ask(.connections) { reply in
                guard case .connections(let connections) = reply else { return nil }
                return try Rendering(connections, as: format)
            }
        case .query(let options, let source):
            let statement = try source.read(standardInput: surroundings.standardInput)
            try await ask(.run(options.job(.query(statement: statement))), statement: statement) { reply in
                guard case .result(let result) = reply else { return nil }
                return try Rendering(result, as: format, isList: false)
            }
        case .schema(let options, let object):
            try await ask(.run(options.job(.schema(object: object)))) { reply in
                guard case .result(let result) = reply else { return nil }
                return try Rendering(result, as: format, isList: object != nil)
            }
        case .dump(let options, let dump):
            let file = try PartialFile(at: dump.output, replacesFile: dump.replacesFile, synchronize: surroundings.synchronize)
            // Also when a denial, a signal or a failure ends this. After `finish` it does nothing.
            defer { file.discard() }
            try await ask(.run(options.job(.dump(format: dump.format, objects: dump.tables, content: dump.content))), with: file.file) { reply in
                guard case .transfer(var transfer) = reply else { return nil }
                transfer.path = try file.finish()
                return try Rendering(transfer, as: format)
            }
        case .restore(let options, let path, let restore):
            let file = try DumpFile.open(path)
            try await ask(.run(options.job(.restore(restore))), with: file.file) { reply in
                guard case .transfer(let transfer) = reply else { return nil }
                return try Rendering(transfer, as: format)
            }
        }
    }

    private func installSkill(_ options: SkillOptions) throws(Failure) {
        let installer = options.folder.map { SkillInstaller(folder: folder($0)) } ?? SkillInstaller(home: surroundings.home)
        let outcome: SkillInstaller.Outcome
        do { outcome = try installer.install(replacingEdits: options.replacesEdits) } catch { throw Failure(error) }
        // The path is the data, for whoever wants to do something with the file.
        try write(TerminalText.escaped(SkillFolder.path(installer.file)) + "\n")
        let remark = switch outcome {
        case .installed: "Installed" + (installer.link.map { ", with the link “\(SkillFolder.path($0))” for Claude Code" } ?? "") + ". New sessions of your agents find it."
        case .updated: "Updated."
        case .unchanged: "It was already installed. Nothing was changed."
        }
        say(remark)
    }

    /// The shell leaves the `~` of `--dir=~/skills` as it is, and then a folder with that name would be created.
    private func folder(_ path: String) -> URL {
        guard path == "~" || path.hasPrefix("~/") else { return URL(filePath: path, directoryHint: .isDirectory) }
        return surroundings.home.appending(path: String(path.dropFirst(2)), directoryHint: .isDirectory)
    }

    // MARK: Requests

    private func ask(_ request: AgentRequest, with file: FileDescriptor? = nil, opensApp: Bool = true, statement: String? = nil,
                     render: (AgentReply) throws -> Rendering?) async throws(Failure) {
        let operation: AgentJob.Operation? = if case .run(let job) = request { job.operation } else { nil }
        let progress = ProgressReport(of: operation, on: status)
        let rendering: Rendering?
        do {
            let reply = try await interruptible(by: surroundings.signals) { try await send(request, with: file, opensApp: opensApp, progress) }
            status.clear()
            rendering = try render(reply)
        } catch let error as Failure {
            throw error
        } catch let error as AgentError {
            throw Failure(error, statement: statement)
        } catch let error as Interrupted {
            // The client answers in another way when the request may have changed something.
            guard progress.wasApproved, let operation else { throw .cancelled(by: error.signal) }
            throw .cancelled(by: error.signal, operation.canChangeData ? "Cancelled after the approval, and before the \(operation.noun) ran." : "Cancelled. The \(operation.noun) was not complete, and its file was deleted.")
        } catch {
            throw Failure(AgentError(.internalError, "\(AppIdentity.cliName) could not handle the reply of \(AppIdentity.appName)."))
        }
        guard let rendering else { throw Failure(AgentError(.internalError, "\(AppIdentity.appName) answered something else.")) }
        try write(rendering.output, after: progress.wasApproved ? operation : nil)
        for remark in rendering.remarks { say(remark) }
    }

    /// Only `app_not_running` is tried again: it means that nothing was sent.
    private func send(_ request: AgentRequest, with file: FileDescriptor?, opensApp: Bool, _ progress: ProgressReport) async throws -> AgentReply {
        let app = AppIdentity.appName
        do { return try await surroundings.client.perform(request, with: file, onProgress: progress.add) } catch let error as AgentError {
            guard opensApp, error.code == .appNotRunning else { throw error }
        }
        say("Opening \(app)…")
        let deadline = ContinuousClock.now + surroundings.openLimit
        let isOpen = try await withDeadline(surroundings.openLimit) { await surroundings.openApp() }
        try Task.checkCancellation()
        guard isOpen else { throw AgentError(.appNotRunning, "\(app) is not running and could not be opened. Open it and try again.") }
        while true {
            do { return try await surroundings.client.perform(request, with: file, onProgress: progress.add) } catch let error as AgentError {
                guard error.code == .appNotRunning else { throw error }
            }
            guard ContinuousClock.now < deadline else {
                throw AgentError(.appNotRunning, "\(app) was opened but it does not answer yet. Try again when it is ready.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Output

    /// - Parameter operation: what was done already, although nobody can read how it went.
    private func write(_ output: String, after operation: AgentJob.Operation? = nil) throws(Failure) {
        do { try Streams.write(output, to: surroundings.standardOutput) } catch {
            let consequence = operation.map { $0.canChangeData ? " The \($0.noun) did run: check before you repeat it." : " The \($0.noun) is complete." } ?? ""
            throw Failure(AgentError(.internalError, "The output could not be written: \(error.message).\(consequence)"))
        }
    }

    private func say(_ line: String) { status.say(TerminalText.escaped(line)) }

    private func end(with failure: Failure, as format: OutputFormat) -> Int32 {
        for line in failure.lines(for: format) { status.say(line) }
        return failure.exitCode
    }
}

/// Tells the user what is going on, and remembers if the request was approved.
private final class ProgressReport: Sendable {
    private let operation: AgentJob.Operation?
    private let status: StatusOutput
    private let approved = Mutex(false)

    init(of operation: AgentJob.Operation?, on status: StatusOutput) {
        self.operation = operation
        self.status = status
    }

    var wasApproved: Bool { approved.withLock { $0 } }

    @Sendable func add(_ step: AgentProgress) {
        let app = AppIdentity.appName
        let line: String
        switch step {
        case .readingFile: line = "Reading the file…"
        case .waitingForUnlock: line = "\(app) is locked. Waiting for the user to unlock it…"
        case .waitingForApproval: line = "Waiting for approval in \(app)…"
        case .estimating: line = wasApproved ? "Checking again how much it reads…" : "Asking the service how much it reads…"
        case .connecting:
            approved.withLock { $0 = true }
            line = "Approved. Connecting…"
        case .running:
            approved.withLock { $0 = true }
            line = verb.map { "Approved. \($0)…" } ?? "Running…"
        case .transferring(let progress):
            return status.show(progress.line(verb ?? "Running"))
        }
        status.say(line)
    }

    /// `nil` for a statement.
    private var verb: String? {
        switch operation {
        case .dump: "Dumping"
        case .restore: "Restoring"
        case .query, .schema, nil: nil
        }
    }
}
