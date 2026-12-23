import DBCore
import DBNet
import Foundation

/// Frames packets over a stream: 3 bytes of length, 1 of sequence number, and payloads of 16 MB or more in several parts.
/// Belongs to one `MySQLLink` and is used by one task at a time.
final class PacketChannel {
    enum Received {
        case packet(Data)
        /// Larger than the limit. It was read and thrown away, so the conversation stays in step.
        case oversized(byteCount: Int)
    }

    static let maximumPartLength = 0xFF_FFFF

    let stream: ByteStream
    private var sequence: UInt8

    init(stream: ByteStream, nextSequence: UInt8 = 0) {
        self.stream = stream
        sequence = nextSequence
    }

    func beginCommand() { sequence = 0 }

    nonisolated(nonsending) func send(_ payload: Data) async throws {
        var rest = payload[...]
        while true {
            let part = rest.prefix(Self.maximumPartLength)
            rest = rest.dropFirst(part.count)
            var packet = Data(capacity: part.count + 4)
            packet.append(littleEndian: UInt32(part.count), bytes: 3)
            packet.append(sequence)
            packet.append(part)
            sequence &+= 1
            try await stream.write(packet)
            // A payload that fills its last part needs an empty one to mark the end.
            if part.count < Self.maximumPartLength { return }
        }
    }

    nonisolated(nonsending) func receive(limit: Int) async throws -> Received {
        var payload = Data()
        var byteCount = 0
        while true {
            let header = try await stream.read(exactly: 4)
            let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
            guard header[3] == sequence else { throw try await outOfSequence(length: length) }
            sequence &+= 1
            byteCount += length
            if byteCount > limit {
                payload = Data()
                try await skip(length)
            } else {
                let part = try await stream.read(exactly: length)
                payload = payload.isEmpty ? part : payload + part
            }
            if length < Self.maximumPartLength { return byteCount > limit ? .oversized(byteCount: byteCount) : .packet(payload) }
        }
    }

    /// For packets that are small in any sane conversation.
    nonisolated(nonsending) func receiveSmall() async throws -> Data {
        guard case .packet(let payload) = try await receive(limit: 1 << 20), !payload.isEmpty else { throw WireReader.malformed }
        return payload
    }

    /// Why the server hung up in the middle of a message, once sending it failed. The number of the packet does not matter: the
    /// server answers to the part that it refused, which may not be the last one that was sent.
    nonisolated(nonsending) func receiveRefusal() async -> ServerError? {
        guard let header = try? await stream.read(exactly: 4) else { return nil }
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
        guard length < 4096, let payload = try? await stream.read(exactly: length) else { return nil }
        return try? ErrorPacket(payload).serverError
    }

    private nonisolated(nonsending) func skip(_ length: Int) async throws {
        var rest = length
        while rest > 0 { rest -= try await stream.read(upTo: rest).count }
    }

    /// A server that hangs up on its own (idle timeout, shutdown, `KILL`) may say why with a number that belongs to no command.
    private nonisolated(nonsending) func outOfSequence(length: Int) async throws -> DBError {
        defer { stream.close() }
        if length > 0, length < 4096 {
            let payload = try await stream.read(exactly: length)
            if payload.first == ErrorPacket.header, let error = try? ErrorPacket(payload) { return .connection(error.serverError.message) }
        }
        return .protocolViolation("The server sent a packet out of order.")
    }
}
