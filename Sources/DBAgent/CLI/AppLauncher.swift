import Foundation

enum AppLauncher {
    /// Runs a program and tells if it ended well. Cancelling the task ends the program.
    static func run(_ executable: String, _ arguments: [String]) async -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
                do {
                    try process.run()
                    // The cancellation may have come too early to find it running.
                    if Task.isCancelled { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(returning: false)
                }
            }
        } onCancel: {
            // Before `run` there is nothing to end, and `terminate` would raise an exception.
            if process.isRunning { process.terminate() }
        }
    }
}
