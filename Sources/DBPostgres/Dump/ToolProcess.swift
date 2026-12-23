import DBCore
import Foundation
import Synchronization
import System

/// One run of a program of PostgreSQL, without a shell and with none of the variables of this app.
///
/// If this app dies, the tool loses its connection and ends too.
final class ToolProcess: Sendable {
    enum Output: Sendable {
        case file(FileDescriptor)
        case read(@Sendable (Data) -> Void)
        case ignored
    }

    struct Exit: Sendable, Hashable {
        /// Status, or number of the signal.
        let code: Int32
        let wasKilled: Bool
        var isClean: Bool { code == 0 && !wasKilled }
    }

    /// The files of the user have nothing for the tools: neither passwords nor services. `/var/empty` is always empty. Without a locale, messages come in English.
    private static let environment = [
        "PATH": "/usr/bin:/bin", "HOME": "/var/empty", "LC_ALL": "C", "PGPASSFILE": "/var/empty/none", "PGSERVICEFILE": "/var/empty/none",
        "PGSYSCONFDIR": "/var/empty", "PGSSLMODE": "disable", "PGGSSENCMODE": "disable", "PGCONNECT_TIMEOUT": "20",
    ]
    /// How long a tool has to end by itself, and how long its output can take to arrive after that.
    private static let patience = 3.0, outputPatience = 1.0

    let name: String
    private let process = Process()
    private let completion: Completion

    /// - Parameter errors: Gets the standard error. Like the reader of the output, it is never called after `finish` returns.
    init(_ path: String, _ arguments: [String], input: FileDescriptor? = nil, output: Output = .ignored,
         errors: (@Sendable (Data) -> Void)? = nil) throws(DBError) {
        name = String(path.split(separator: "/").last ?? "")
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.environment = Self.environment
        process.currentDirectoryURL = URL(filePath: "/", directoryHint: .isDirectory)
        process.standardInput = input.map { FileHandle(fileDescriptor: $0.rawValue, closeOnDealloc: false) } ?? FileHandle.nullDevice

        var readers: [(Pipe, @Sendable (Data) -> Void)] = []
        func pipe(to reader: @escaping @Sendable (Data) -> Void) -> Pipe {
            let pipe = Pipe()
            readers.append((pipe, reader))
            return pipe
        }
        switch output {
        case .file(let file): process.standardOutput = FileHandle(fileDescriptor: file.rawValue, closeOnDealloc: false)
        case .read(let reader): process.standardOutput = pipe(to: reader)
        case .ignored: process.standardOutput = FileHandle.nullDevice
        }
        if let errors { process.standardError = pipe(to: errors) } else { process.standardError = FileHandle.nullDevice }

        let completion = Completion(openPipes: readers.count)
        self.completion = completion
        for (pipe, reader) in readers {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                completion.received(data, by: reader)
            }
        }
        process.terminationHandler = { process in
            completion.exited(Exit(code: process.terminationStatus, wasKilled: process.terminationReason == .uncaughtSignal))
            // Somebody else could keep the pipes open.
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.outputPatience) { completion.giveUpOnPipes() }
        }
        do {
            try process.run()
        } catch {
            for (pipe, _) in readers { pipe.fileHandleForReading.readabilityHandler = nil }
            throw .unsupported("\(path) could not be started.")
        }
    }

    deinit { stop() }

    var processID: pid_t { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    /// Returns when the process ended and its output was read. Cancelling the task stops the process.
    func finish() async -> Exit {
        await withTaskCancellationHandler {
            await completion.wait()
        } onCancel: {
            stop()
        }
    }

    /// Asks it to end, which makes it cancel what the server does, and does not take no for an answer.
    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.patience) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    // MARK: Ending

    private final class Completion: Sendable {
        private struct State {
            var exit: Exit?
            var openPipes: Int
            var waiting: [CheckedContinuation<Exit, Never>] = []
            var isComplete: Bool { exit != nil && openPipes == 0 }
        }
        private let state: Mutex<State>

        init(openPipes: Int) { state = Mutex(State(openPipes: openPipes)) }

        /// Under the lock, so that nobody gets anything after the end.
        func received(_ data: Data, by reader: (Data) -> Void) {
            change { state in
                guard state.openPipes > 0 else { return }
                if data.isEmpty { state.openPipes -= 1 } else { reader(data) }
            }
        }

        func exited(_ exit: Exit) { change { $0.exit = exit } }
        func giveUpOnPipes() { change { $0.openPipes = 0 } }

        private func change(_ body: (inout State) -> Void) {
            let (exit, waiting) = state.withLock { state -> (Exit?, [CheckedContinuation<Exit, Never>]) in
                body(&state)
                guard state.isComplete else { return (nil, []) }
                defer { state.waiting = [] }
                return (state.exit, state.waiting)
            }
            if let exit { waiting.forEach { $0.resume(returning: exit) } }
        }

        func wait() async -> Exit {
            await withCheckedContinuation { continuation in
                let exit = state.withLock { state -> Exit? in
                    if state.isComplete { return state.exit }
                    state.waiting.append(continuation)
                    return nil
                }
                if let exit { continuation.resume(returning: exit) }
            }
        }
    }
}

/// The start of what a program writes.
final class CappedOutput: Sendable {
    private let limit: Int
    private let content = Mutex(Data())

    init(limit: Int) { self.limit = limit }

    var data: Data { content.withLock { $0 } }
    func append(_ data: Data) { content.withLock { $0.append(data.prefix(limit - $0.count)) } }
}
