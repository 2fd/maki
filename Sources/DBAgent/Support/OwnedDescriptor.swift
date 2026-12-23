import Darwin
import Synchronization
import System

/// A descriptor that closes when nobody uses it any more, on every path.
final class OwnedDescriptor: Sendable {
    let file: FileDescriptor

    init(_ descriptor: Int32) { file = FileDescriptor(rawValue: descriptor) }

    deinit { Self.discard(file.rawValue) }

    /// Another process may have sent the descriptor of anything. The last close of a terminal waits until somebody reads its output, unless it
    /// is in non-blocking mode.
    static func discard(_ descriptor: Int32) {
        var status = stat()
        if fstat(descriptor, &status) != 0 || status.st_mode & S_IFMT != S_IFREG { _ = fcntl(descriptor, F_SETFL, O_NONBLOCK) }
        if !OpenDatabases.keep(descriptor) { close(descriptor) }
    }
}

/// Descriptors that somebody sent of a SQLite file that this app has open. The locks of a file belong to the whole process, and closing any of its
/// descriptors takes them all away. Then another program could write in the middle of what a session is doing. So these wait until it ends (LITE-3).
public enum OpenDatabases {
    typealias Check = @Sendable (FileDescriptor) -> Bool

    /// Closes a file that the user chose, now or when no session has it open. Before there is an `AgentServer`, nobody knows whether one does.
    @Sendable public static func close(_ file: FileDescriptor) { OwnedDescriptor.discard(file.rawValue) }

    private struct State {
        var isOpen: Check?
        var kept: [Int32] = []
        var isWaiting = false
    }
    private static let state = Mutex(State())

    static func use(_ check: @escaping Check) { state.withLock { $0.isOpen = check } }

    /// Takes the descriptor, unless it can be closed now.
    static func keep(_ descriptor: Int32) -> Bool {
        guard let isOpen = state.withLock({ $0.isOpen }), isOpen(FileDescriptor(rawValue: descriptor)) else { return false }
        let startsWaiting = state.withLock { state in
            state.kept.append(descriptor)
            defer { state.isWaiting = true }
            return !state.isWaiting
        }
        if startsWaiting { Task { await closeWhenPossible() } }
        return true
    }

    private static func closeWhenPossible(checkingEvery pause: Duration = .seconds(1)) async {
        while true {
            try? await Task.sleep(for: pause)
            let (kept, isOpen) = state.withLock { ($0.kept, $0.isOpen) }
            let free = kept.filter { isOpen?(FileDescriptor(rawValue: $0)) != true }
            // Out of the list before they are closed: from then on the number can be the one of another file.
            let isDone = state.withLock { state in
                state.kept.removeAll(where: free.contains)
                if state.kept.isEmpty { state.isWaiting = false }
                return state.kept.isEmpty
            }
            for descriptor in free { Darwin.close(descriptor) }
            if isDone { return }
        }
    }
}
