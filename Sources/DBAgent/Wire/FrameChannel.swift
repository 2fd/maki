import Darwin
import Dispatch
import Foundation
import System

enum ChannelError: Error {
    case disconnected
    /// More than `FrameChannel.maximumFrame` bytes (SEC-4).
    case messageTooLarge
}

/// What one message brought.
struct Frame {
    var body = Data()
    /// The first file that came with it. The rest are closed as they arrive.
    private(set) var file: OwnedDescriptor?
    private(set) var fileCount = 0

    mutating func take(_ descriptor: Int32) {
        fileCount += 1
        if file == nil { file = OwnedDescriptor(descriptor) } else { OwnedDescriptor.discard(descriptor) }
    }
}

/// Messages over a stream socket: four bytes with the length, big endian, and the body. One of them may bring an open file.
///
/// It owns the descriptor and closes it when it goes away. That is safe because nothing outlives its calls: each wait ends
/// only after its dispatch source stopped watching the descriptor. One task may receive while another one sends.
final class FrameChannel: Sendable {
    static let maximumFrame = 4 * 1024 * 1024
    private static let chunk = 64 * 1024

    let descriptor: Int32
    private let isSafeToWrite: Bool

    init(owning descriptor: Int32) {
        self.descriptor = descriptor
        isSafeToWrite = SocketDescriptor.configure(descriptor)
        var size = Int32(256 * 1024)
        for option in [SO_SNDBUF, SO_RCVBUF] {
            setsockopt(descriptor, SOL_SOCKET, option, &size, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    deinit { close(descriptor) }

    /// The body alone. Files that came with it are closed.
    func receive() async throws -> Data { try await receiveFrame().body }

    func receiveFrame() async throws -> Frame {
        var frame = Frame()
        let length = try await read(4, &frame).reduce(0) { $0 << 8 | Int($1) }
        guard length <= Self.maximumFrame else { throw ChannelError.messageTooLarge }
        frame.body = try await read(length, &frame)
        return frame
    }

    /// - Parameter file: the other end gets a descriptor of its own for it.
    func send(_ body: Data, with file: FileDescriptor? = nil) async throws {
        var pending = try Self.frame(body), file = file
        while true {
            try Task.checkCancellation()
            pending = try write(pending, &file)
            guard !pending.isEmpty else { return }
            try await SocketDescriptor.wait(for: .write, on: descriptor)
        }
    }

    /// Sends a short message to a client that will not be attended. It does not wait: the client may never read.
    func sendWithoutWaiting(_ body: Data) {
        var file: FileDescriptor?
        if let frame = try? Self.frame(body) { _ = try? write(frame, &file) }
    }

    /// The other end can read what was sent, and then finds the end. What it says still arrives.
    func finishSending() { shutdown(descriptor, SHUT_WR) }

    /// Returns when the other end closes or sends something, which is a protocol error while its request is being attended.
    /// Also returns when the task is cancelled.
    func waitForEnd() async {
        try? await SocketDescriptor.wait(for: .read, on: descriptor)
    }

    private static func frame(_ body: Data) throws -> Data {
        guard body.count <= maximumFrame else { throw ChannelError.messageTooLarge }
        return withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    }

    /// Returns what did not fit in the buffer of the socket. `file` goes with the first byte, and then it is `nil`.
    private func write(_ data: Data, _ file: inout FileDescriptor?) throws -> Data {
        guard isSafeToWrite else { throw ChannelError.disconnected }
        var pending = data
        while !pending.isEmpty {
            let passed = file
            let count = pending.withUnsafeBytes { bytes in
                passed.map { AncillaryDescriptors.send(bytes, with: $0.rawValue, on: descriptor) } ?? Darwin.send(descriptor, bytes.baseAddress, bytes.count, 0)
            }
            if count >= 0 {
                if count > 0 { file = nil }
                pending = pending.dropFirst(count)
            } else if errno == EAGAIN || (passed != nil && errno == EMSGSIZE) {
                // The second one: there is room for some bytes, and not for the descriptor.
                break
            } else if errno != EINTR {
                throw ChannelError.disconnected
            }
        }
        return pending
    }

    /// Grows with what arrives, so that a length alone does not reserve memory.
    private func read(_ count: Int, _ frame: inout Frame) async throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(count, Self.chunk))
        while data.count < count {
            try Task.checkCancellation()
            let received = buffer.withUnsafeMutableBytes { bytes in
                AncillaryDescriptors.receive(UnsafeMutableRawBufferPointer(rebasing: bytes[..<min(bytes.count, count - data.count)]), on: descriptor) { frame.take($0) }
            }
            if received > 0 {
                data.append(contentsOf: buffer[..<received])
            } else if received < 0, errno == EAGAIN {
                try await SocketDescriptor.wait(for: .read, on: descriptor)
            } else if received == 0 || errno != EINTR {
                throw ChannelError.disconnected
            }
        }
        return data
    }
}

enum SocketDescriptor {
    enum Readiness { case read, write }

    /// Never blocks, never kills the process when the other end closes, and is not inherited by the programs the app starts.
    ///
    /// Returns `false` when writing would still raise SIGPIPE: macOS refuses the option if the other end already closed.
    @discardableResult
    static func configure(_ descriptor: Int32) -> Bool {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var enabled = Int32(1)
        return setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// Returns once the descriptor is ready, or throws when the task is cancelled. Either way nobody watches it any more, so
    /// the caller may close it.
    static func wait(for readiness: Readiness, on descriptor: Int32) async throws {
        let queue = DispatchQueue.global(qos: .userInitiated)
        let source: any DispatchSourceProtocol & Sendable = switch readiness {
        case .read: DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        case .write: DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        }
        // Every path goes through the cancel handler, which Dispatch calls exactly once.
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
