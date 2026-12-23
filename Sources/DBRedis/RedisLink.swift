import DBCore
import DBNet
import Foundation

/// One connection: sends commands and reads their replies in order.
///
/// It does not recover from errors. Whoever gets one must close the link, because a late reply would be taken for the
/// answer to the next command.
actor RedisLink {
    /// How much of a cut reply is read and thrown away to keep the connection. Past it, reconnecting is cheaper.
    static let maximumDrain = 64 << 20
    private static let chunk = 256 << 10

    private let stream: ByteStream
    private let drainLimit: Int
    private var parser = RESPParser(maximumStringLength: ReplyBuilder.maximumBytes)
    /// Open levels of a push message, which may arrive in parts.
    private var messageLevels = 0
    /// How long the server may take to send or accept something. `nil` leaves it to the caller.
    private var patience: Duration?

    init(_ stream: ByteStream, drainLimit: Int = maximumDrain) {
        self.stream = stream
        self.drainLimit = drainLimit
    }

    nonisolated var isOpen: Bool { stream.isOpen }
    nonisolated func close() { stream.close() }
    func setPatience(_ patience: Duration?) { self.patience = patience }

    func send(_ commands: [[Data]]) async throws { try await send(encoded: Self.encode(commands)) }

    /// Commands that do not fit in memory go in several calls; all of them but the first one must say that they continue.
    func send(encoded bytes: Data, continues: Bool = false) async throws {
        guard try continues || nextToken() == nil else { throw DBError.protocolViolation("The server sent a reply that nobody asked for.") }
        try await inTime { [stream] in try await stream.write(bytes) }
    }

    /// Reads one reply. When the rest of a cut reply is too long to read, closes the link and returns what it has.
    func receive(rowLimit: Int? = nil, itemsPerRow: Int = 1) async throws -> RedisReply {
        var builder = ReplyBuilder(rowLimit: rowLimit, itemsPerRow: itemsPerRow)
        var drained = 0
        defer { parser.isDiscarding = false }
        while true {
            while let token = try nextToken() {
                if let reply = builder.add(token) { return reply }
                parser.isDiscarding = builder.isDiscarding
            }
            let bytes = try await receiveBytes()
            if builder.isDiscarding || parser.isSkippingString { drained += bytes.count }
            guard drained <= drainLimit else {
                stream.close()
                return builder.abandon()
            }
            parser.append(bytes)
        }
    }

    /// Reads a reply piece by piece, with its long strings in parts. After the token that opens a list, `receive` reads one element.
    func receiveToken() async throws -> RESPParser.Token {
        parser.isSplitting = true
        defer { parser.isSplitting = false }
        while true {
            if let token = try nextToken() { return token }
            parser.append(try await receiveBytes())
        }
    }

    private func receiveBytes() async throws -> Data { try await inTime { [stream] in try await stream.read(upTo: Self.chunk) } }

    private func inTime<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withTimeout(patience, "The server stopped answering.", operation: operation)
    }

    /// Skips push messages, which arrive between replies and are not part of them.
    private func nextToken() throws -> RESPParser.Token? {
        while let token = try parser.next() {
            switch token {
            case .open(.push): messageLevels = 1
            case .open where messageLevels > 0: messageLevels += 1
            case .close where messageLevels > 0: messageLevels -= 1
            case _ where messageLevels > 0: break
            default: return token
            }
            parser.isDiscarding = messageLevels > 0
        }
        return nil
    }

    /// Commands are arrays of bulk strings, so an argument can hold any byte without escaping.
    static func encode(_ commands: [[Data]]) -> Data {
        var output = Data()
        output.reserveCapacity(commands.joined().reduce(0) { $0 + $1.count + 16 })
        for arguments in commands {
            output.append(contentsOf: "*\(arguments.count)\r\n".utf8)
            for argument in arguments {
                output.append(contentsOf: "$\(argument.count)\r\n".utf8)
                output.append(argument)
                output.append(contentsOf: "\r\n".utf8)
            }
        }
        return output
    }
}

/// Anything that can be an argument of a command.
protocol RequestArgument {
    var requestBytes: Data { get }
}
extension Data: RequestArgument { var requestBytes: Data { self } }
extension String: RequestArgument { var requestBytes: Data { Data(utf8) } }
extension Int: RequestArgument { var requestBytes: Data { Data(String(self).utf8) } }
extension Int64: RequestArgument { var requestBytes: Data { Data(String(self).utf8) } }

func request(_ arguments: any RequestArgument...) -> [Data] { arguments.map(\.requestBytes) }
