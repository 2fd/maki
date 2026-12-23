import DBCore
import Foundation
import Synchronization

public struct CommandOutput: Sendable {
    public var status: Int32
    public var output: Data
    public var errors: Data
    public init(status: Int32, output: Data = Data(), errors: Data = Data()) {
        self.status = status
        self.output = output
        self.errors = errors
    }
}

/// Runs a program to its end. Tests give answers of their own.
public protocol CommandRunning: Sendable {
    /// - Parameters:
    ///   - environment: All of it. Nothing is inherited.
    /// - Throws: `DBError.timeout`, `.cancelled`, or `.authentication` when the program does not start.
    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: Duration) async throws -> CommandOutput
}

/// Without a shell, without input, and with a limit for what it reads.
public struct CommandRunner: CommandRunning {
    private static let outputLimit = 64 << 10

    public init() {}

    public func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: Duration) async throws -> CommandOutput {
        let command = RunningCommand(limit: Self.outputLimit)
        defer { command.stop() }
        return try await withTimeout(timeout, "“\(executable.lastPathComponent)” did not finish in time.") {
            try command.start(executable, arguments, environment)
            return try await command.result.value()
        }
    }
}

private final class RunningCommand: Sendable {
    private struct State {
        var output = Data(), errors = Data()
        /// Of the two pipes and the process.
        var open = 3
        var status: Int32?
    }

    let result = OneShot<CommandOutput>()
    private let process = Process()
    private let state = Mutex(State())
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func start(_ executable: URL, _ arguments: [String], _ environment: [String: String]) throws(DBError) {
        guard !Task.isCancelled else { throw .cancelled }
        let output = Pipe(), errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        follow(output, \.output)
        follow(errors, \.errors)
        process.terminationHandler = { process in
            self.update { $0.status = process.terminationStatus }
            // A program that it left in the background can keep the pipes open.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                self.finish()
                for pipe in [output, errors] { pipe.fileHandleForReading.readabilityHandler = nil }
            }
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            for pipe in [output, errors] { pipe.fileHandleForReading.readabilityHandler = nil }
            throw .authentication("“\(executable.lastPathComponent)” could not be started.")
        }
    }

    private func follow(_ pipe: Pipe, _ part: WritableKeyPath<State, Data> & Sendable) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return self.update { _ in }
            }
            // What passes the limit is read and dropped, so that the program does not wait for ever.
            self.state.withLock { $0[keyPath: part].append(data.prefix(self.limit - $0[keyPath: part].count)) }
        }
    }

    private func update(_ change: (inout State) -> Void) {
        let isOver = state.withLock { state in
            change(&state)
            state.open -= 1
            return state.open == 0
        }
        if isOver { finish() }
    }

    private func finish() {
        let output = state.withLock { CommandOutput(status: $0.status ?? -1, output: $0.output, errors: $0.errors) }
        result.resolve(.success(output))
    }

    /// Also what it started: `gcloud` is a script that waits for another program.
    func stop() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        // Each `Process` has a group of its own.
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in if process.isRunning { kill(target, SIGKILL) } }
    }
}
