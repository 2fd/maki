import Darwin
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
        close(descriptor)
    }
}
