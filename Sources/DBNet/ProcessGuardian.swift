import Darwin
import DBCore
import Foundation
import Synchronization

/// Stops another process when this one dies, even by a crash or `SIGKILL`, which leave no chance to clean up.
///
/// A small shell waits on a pipe whose only write end is here. The kernel closes it however this process ends, and then the
/// shell stops the watched process.
final class ProcessGuardian: Sendable {
    private enum State {
        case idle(FileHandle)
        case watching(FileHandle)
        case dismissed
    }

    /// Without a process number there is nothing to stop. A line after it means that the process ended by itself.
    private static let script = #"read -r pid || exit 0; read -r line || kill "$pid""#
    private let shell = Process()
    private let state: Mutex<State>

    init() throws(DBError) {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        // A copy of this end in another child would keep the pipe open after this process died.
        _ = fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC)
        // If somebody stopped the shell, writing must not end this process.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        state = Mutex(.idle(writer))
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", Self.script]
        // Not the pipe itself: a running `Process` would keep the write end open after this object is gone.
        shell.standardInput = pipe.fileHandleForReading
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        defer { try? pipe.fileHandleForReading.close() }
        do { try shell.run() } catch { throw .tunnel("The process that supervises the tunnel could not be started.") }
    }

    var processIdentifier: pid_t { shell.processIdentifier }

    /// Does nothing after `dismiss()`, because the process may end before its number is known here.
    func watch(_ process: pid_t) {
        state.withLock { state in
            guard case .idle(let writer) = state else { return }
            Self.write("\(process)\n", to: writer)
            state = .watching(writer)
        }
    }

    /// Call it when the watched process ended: its number may soon belong to another one.
    func dismiss() {
        state.withLock { state in
            switch state {
            case .idle(let writer): try? writer.close()
            case .watching(let writer):
                Self.write("\n", to: writer)
                try? writer.close()
            case .dismissed: break
            }
            state = .dismissed
        }
    }

    private static func write(_ text: String, to writer: FileHandle) {
        let bytes = Array(text.utf8)
        _ = Darwin.write(writer.fileDescriptor, bytes, bytes.count)
    }
}
