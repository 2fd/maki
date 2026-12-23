import Foundation
import Synchronization
import System

/// Buffered output of a dump. Use it from one task at a time.
///
/// Writes block the calling thread while the disk works, which is short for a file.
public final class DumpWriter: Sendable {
    public let file: FileDescriptor
    private let state = Mutex(State())
    private static let bufferSize = 1 << 18

    private struct State {
        var buffer = Data()
        var bytes: Int64 = 0
        var failure: DBError?
    }

    public init(_ file: FileDescriptor) { self.file = file }

    /// Everything given to `write`, including what is still in the buffer.
    public var bytes: Int64 { state.withLock { $0.bytes } }

    /// After an error, every other call throws the same one: part of the data may be in the file, and writing more would hide it.
    public func write(_ data: Data) throws {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.bytes += Int64(data.count)
            guard state.buffer.count + data.count >= Self.bufferSize else { return state.buffer.append(data) }
            // Without a copy: one value can be hundreds of megabytes.
            try flush(&state)
            try send(data, &state)
        }
    }

    public func write(_ text: String) throws { try write(Data(text.utf8)) }

    /// Must be called at the end: what is in the buffer is not in the file until then.
    public func flush() throws { try state.withLock { try flush(&$0) } }

    private func flush(_ state: inout State) throws {
        if let failure = state.failure { throw failure }
        guard !state.buffer.isEmpty else { return }
        try send(state.buffer, &state)
        state.buffer.removeAll(keepingCapacity: true)
    }

    private func send(_ data: Data, _ state: inout State) throws {
        do {
            _ = try data.withUnsafeBytes { try file.writeAll($0) }
        } catch let error as Errno {
            let failure = DBError.file(error == .noSpace ? "There is not enough space on the disk." : "The file could not be written: \(error.description).")
            state.failure = failure
            throw failure
        }
    }
}

/// Input of a restore: a regular file, read by position, so that several readers can share the descriptor.
public final class DumpReader: Sendable {
    public let file: FileDescriptor
    /// When the reader was made. It gives nothing after this, even if the file grows.
    public let size: Int64
    private let position = Mutex(Int64(0))

    public init(_ file: FileDescriptor) throws {
        var status = stat()
        guard fstat(file.rawValue, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw DBError.file("It is not a regular file.") }
        self.file = file
        size = status.st_size
    }

    public var offset: Int64 { position.withLock { $0 } }
    public func seek(to offset: Int64) { position.withLock { $0 = min(max(0, offset), size) } }

    /// Up to `count` bytes, and never more than 4 MB: sizes come from the file, so they cannot decide how much memory to take.
    /// Empty only at the end of the file.
    public func read(upTo count: Int) throws -> Data {
        try position.withLock { position in
            // In this order, no `count` can overflow.
            var data = Data(count: Int(min(Int64(max(0, count)), 1 << 22, size - position)))
            guard !data.isEmpty else { return data }
            do {
                let read = try data.withUnsafeMutableBytes { try file.read(fromAbsoluteOffset: position, into: $0) }
                position += Int64(read)
                return data.prefix(read)
            } catch let error as Errno {
                throw DBError.file("The file could not be read: \(error.description).")
            }
        }
    }

    /// Exactly `count` bytes, or an error if the file ends before.
    public func read(exactly count: Int) throws -> Data {
        guard count <= size - offset else { throw isCut }
        var data = Data()
        while data.count < count {
            let part = try read(upTo: count - data.count)
            guard !part.isEmpty else { throw isCut }
            data.append(part)
        }
        return data
    }

    private var isCut: DBError { .file("The file is cut: it ends before it should.") }
}
