import Darwin
import Foundation

/// The code of a system call that failed.
struct SystemError: Error, Hashable {
    var code: Int32
    var message: String { String(cString: strerror(code)) }
}

/// Whole reads and writes. The other end may have left the descriptor in non-blocking mode, so both wait when they have to.
enum Streams {
    static func write(_ text: String, to descriptor: Int32) throws(SystemError) {
        var pending = Data(text.utf8)[...]
        while !pending.isEmpty {
            let count = pending.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count >= 0 { pending = pending.dropFirst(count) } else { try recover(errno, descriptor, POLLOUT) }
        }
    }

    /// `nil` when there are more than `limit` bytes.
    static func read(_ descriptor: Int32, limit: Int) throws(SystemError) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                try recover(errno, descriptor, POLLIN)
                continue
            }
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[..<count])
            guard data.count <= limit else { return nil }
        }
    }

    private static func recover(_ code: Int32, _ descriptor: Int32, _ event: Int32) throws(SystemError) {
        switch code {
        case EINTR: return
        case EAGAIN:
            var state = pollfd(fd: descriptor, events: Int16(event), revents: 0)
            _ = poll(&state, 1, -1)
        default: throw SystemError(code: code)
        }
    }
}

extension StatementSource {
    /// The exact text: what the user approves is what is in the file.
    func read(standardInput: Int32) throws(Failure) -> String {
        let text = switch self {
        case .text(let text): text
        case .standardInput: try Self.read(standardInput, name: "The standard input")
        case .file(let path): try Self.read(path)
        }
        guard !text.allSatisfy(\.isWhitespace) else { throw Self.failure("The statement is empty.") }
        return text
    }

    private static func read(_ path: String) throws(Failure) -> String {
        let name = "“\(path)”"
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure("\(name) could not be read: \(SystemError(code: errno).message).") }
        defer { close(descriptor) }
        return try read(descriptor, name: name)
    }

    private static func read(_ descriptor: Int32, name: String) throws(Failure) -> String {
        let data: Data?
        do { data = try Streams.read(descriptor, limit: FrameChannel.maximumFrame) } catch {
            throw failure("\(name) could not be read: \(error.message).")
        }
        guard let data else {
            throw Failure(AgentError(.messageTooLarge, "\(name) is larger than \(FrameChannel.maximumFrame / 1024 / 1024) MB."))
        }
        guard let text = String(validating: data, as: UTF8.self) else { throw failure("\(name) is not UTF-8 text.") }
        return text
    }

    private static func failure(_ message: String) -> Failure { Failure(code: "usage", exitCode: 2, message: message) }
}
