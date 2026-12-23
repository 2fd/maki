import Foundation

/// Client programs of a local PostgreSQL installation. None of them starts a server. Tests that need one are skipped without it.
enum ClientPrograms {
    private static let folders = ["/opt/homebrew/opt/libpq/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        + (14...20).map { "/opt/homebrew/opt/postgresql@\($0)/bin" }

    static func path(_ tool: String) -> String? {
        folders.map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Outcome: Sendable {
        var status: Int32
        var output: String
    }

    struct Running: Sendable {
        fileprivate let processID: Int32
        fileprivate let outcome: Task<Outcome, any Error>

        func interrupt() { kill(processID, SIGINT) }

        /// A program that hangs is stopped, and the test fails because of its output.
        func finish(within limit: Duration = .seconds(20)) async throws -> Outcome {
            let watch = Task { [processID] in
                do { try await Task.sleep(for: limit) } catch { return }
                kill(processID, SIGTERM)
            }
            defer { watch.cancel() }
            return try await outcome.value
        }
    }

    static func start(_ tool: String, _ arguments: [String], environment: [String: String] = [:], input: String = "") throws -> Running {
        guard let path = path(tool) else { throw TestFailure("\(tool) is not installed") }
        let process = Process(), output = Pipe(), stdin = Pipe()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        process.standardInput = stdin
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let processID = process.processIdentifier
        return Running(processID: processID, outcome: Task.detached {
            // In a thread of its own. The few threads of the tasks are for the fake server, which could not answer the program that this waits for.
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(with: Result {
                        let data = try output.fileHandleForReading.readToEnd() ?? Data()
                        process.waitUntilExit()
                        return Outcome(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
                    })
                }
            }
        })
    }
}
