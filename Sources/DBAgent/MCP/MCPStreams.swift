import Darwin
import Foundation
import Synchronization

/// The messages of the client, one in each line.
enum MCPInput {
    enum Line: Sendable, Equatable { case message(Data), tooLong }

    /// JSON can write a character of a statement with six.
    static let maximumLine = 2 * FrameChannel.maximumFrame

    /// Ends when the client closes its side. The reads wait in a thread of their own, because those of Swift concurrency are few.
    static func lines(of descriptor: Int32, limit: Int = maximumLine) -> AsyncStream<Line> {
        AsyncStream { continuation in
            Thread.detachNewThread {
                var pending = Data(), isTooLong = false
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    if count < 0, errno == EAGAIN {
                        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                        _ = poll(&state, 1, -1)
                        continue
                    }
                    guard count > 0 else { break }
                    var rest = buffer[..<count]
                    while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                        pending.append(contentsOf: rest[..<end])
                        if isTooLong || pending.count > limit { continuation.yield(.tooLong) } else if !pending.isEmpty { continuation.yield(.message(pending)) }
                        (pending, isTooLong) = (Data(), false)
                        rest = rest[(end + 1)...]
                    }
                    // What is over the limit is not kept, but its end has to be found.
                    if isTooLong || pending.count + rest.count > limit { (pending, isTooLong) = (Data(), true) } else { pending.append(contentsOf: rest) }
                }
                continuation.finish()
            }
        }
    }
}

/// Whole messages, one after the other, also when several calls end at once.
final class MCPOutput: Sendable {
    private let descriptor: Mutex<Int32>

    init(_ descriptor: Int32) { self.descriptor = Mutex(descriptor) }

    /// A client that does not read any more closes the standard input too, and that is what ends the server.
    func send(_ message: [String: JSONValue]) {
        var message = message
        message["jsonrpc"] = "2.0"
        let line = JSONValue.object(message).line + "\n"
        descriptor.withLock { try? Streams.write(line, to: $0) }
    }
}

/// Tells the client how a call goes, if it asked for it. It repeats the last step now and then: some clients count their time limit from the
/// last message.
final class MCPProgress: Sendable {
    private struct State { var count: Int64 = 0; var message: String?; var isOver = false }

    private let token: JSONValue?
    private let output: MCPOutput
    private let state = Mutex(State())

    /// - Parameter token: `nil` if the client did not ask.
    init(token: JSONValue?, output: MCPOutput) { (self.token, self.output) = (token, output) }

    func say(_ message: String) { send { $0.message = message } }
    func `repeat`() { send { _ in } }
    /// Nothing about the call can follow its reply, or its cancellation.
    func finish() { state.withLock { $0.isOver = true } }

    private func send(_ change: (inout State) -> Void) {
        state.withLock { state in
            change(&state)
            guard let token, !state.isOver, let message = state.message else { return }
            state.count += 1
            output.send(["method": "notifications/progress", "params": ["progressToken": token, "progress": .int(state.count), "message": .string(message)]])
        }
    }
}
