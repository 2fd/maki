import Darwin
import DBCore
import Foundation

/// A connection with another process of this Mac. Reads and writes suspend the task instead of blocking its thread.
///
/// One task may read while another one writes.
final class LocalSocket: Sendable {
    private static let maximumRead = 1 << 18
    private static let closed = DBError.connection("The program closed its connection.")

    private let descriptor: Int32

    /// Takes over the descriptor, which closes when nobody uses this any more.
    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        Self.configure(descriptor)
        // The default is 8 KB, and each one of them would cost a change of process.
        var size = Int32(Self.maximumRead)
        for option in [SO_SNDBUF, SO_RCVBUF] { setsockopt(descriptor, SOL_SOCKET, option, &size, socklen_t(MemoryLayout<Int32>.size)) }
    }

    deinit { Darwin.close(descriptor) }

    /// Ends the connection. Who reads or writes wakes up; the descriptor stays until they are done.
    func close() { shutdown(descriptor, SHUT_RDWR) }

    /// The process at the other end, according to the kernel. `nil` if it left, or if this is not a Unix socket.
    var peer: pid_t? {
        var process = pid_t(0), size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0, process > 0 else { return nil }
        return process
    }

    /// Empty at the end of the connection.
    func read(upTo count: Int = maximumRead) async throws -> Data {
        while true {
            try Task.checkCancellation()
            let (data, code) = withUnsafeTemporaryAllocation(byteCount: min(count, Self.maximumRead), alignment: 1) { buffer -> (Data?, Int32) in
                let received = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
                return received < 0 ? (nil, errno) : (Data(buffer[..<received]), 0)
            }
            if let data { return data }
            if code == EAGAIN { try await Self.wait(for: .read, on: descriptor) } else if code != EINTR { throw Self.closed }
        }
    }

    func read(exactly count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            let part = try await read(upTo: count - data.count)
            guard !part.isEmpty else { throw Self.closed }
            data.append(part)
        }
        return data
    }

    func write(_ data: Data) async throws {
        var rest = data[...]
        while !rest.isEmpty {
            try Task.checkCancellation()
            let sent = rest.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if sent >= 0 {
                rest = rest.dropFirst(sent)
            } else if errno == EAGAIN {
                try await Self.wait(for: .write, on: descriptor)
            } else if errno != EINTR {
                throw Self.closed
            }
        }
    }

    // MARK: Waiting

    enum Readiness { case read, write }

    /// Never blocks, never ends this process when the other side leaves, and is not inherited by the programs that this app starts.
    static func configure(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var isEnabled = Int32(1)
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &isEnabled, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Returns when the descriptor is ready, or throws when the task is cancelled. Either way, nobody watches it any more.
    static func wait(for readiness: Readiness, on descriptor: Int32) async throws {
        let queue = DispatchQueue.global(qos: .userInitiated)
        let source: any DispatchSourceProtocol & Sendable = switch readiness {
        case .read: DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        case .write: DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        }
        // Every path ends in the cancel handler, which runs exactly once.
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                source.setEventHandler { source.cancel() }
                source.setCancelHandler { continuation.resume() }
                source.activate()
            }
        } onCancel: {
            source.cancel()
        }
        try Task.checkCancellation()
    }
}
