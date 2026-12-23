import CryptoKit
import DBCore
import Foundation
import Network
import Synchronization

/// A TCP connection, with TLS when configured, read and written as a stream of bytes.
///
/// Every error is a `DBError`. Any task may write or close at any time; only one task may read at a time.
/// Cancelling a read throws `DBError.cancelled` without consuming anything, so the stream stays usable. To keep reading
/// after the calling task was cancelled (e.g. to drain a cancelled query), read from another task.
public final class ByteStream: Sendable {
    public static let defaultBufferLimit = 64 << 20

    public var isEncrypted: Bool { transport.isEncrypted }
    /// SHA-256 of the DER certificate that the server presented.
    public var peerCertificateSHA256: Data? { transport.peerCertificate.map { Data(SHA256.hash(data: $0)) } }
    /// `tls-server-end-point`, which ties a login to this connection. `nil` in plaintext, or when the certificate has no hash that defines it.
    var serverEndPoint: Data? { transport.peerCertificate.flatMap(ServerEndPoint.hash) }
    /// What the `StartTLSPrelude` captured. `nil` when the connection did not upgrade to TLS through a prelude.
    public var preludeData: Data? { transport.preludeData }

    private let transport: Connector.Transport
    private let bufferLimit: Int
    private let state = Mutex(State())

    fileprivate struct State {
        var buffer = ReceiveBuffer()
        var isReceiving = false
        var reader: Reader?
        var lastReaderID = 0
        /// Set once nothing else will arrive.
        var end: DBError?
    }

    fileprivate enum Demand {
        case exactly(Int)
        case upTo(Int)
        case line(maximum: Int)
    }

    fileprivate struct Reader {
        let id: Int
        let demand: Demand
        let continuation: CheckedContinuation<Data, any Error>
    }

    /// Received ahead of the reader, so that a server that hangs up is noticed while idle.
    private static let readAhead = 1 << 20
    private static let maximumSegment = 256 << 10

    // MARK: Connecting

    /// Opens a connection and, unless `tls.mode` is `disable`, encrypts it.
    ///
    /// - Parameters:
    ///   - tls: Without a prelude, `require` and up expect a port that only speaks TLS. The CA file only matters for the `verify` modes. The
    ///     client certificate is shown to servers that ask for one.
    ///   - tlsServerName: Name for SNI and `verify-full`. It differs from `endpoint.host` when going through a tunnel (ENG-2), and when the
    ///     connection says the address of the server too (`hostaddr`).
    ///   - prelude: Protocols with STARTTLS pass theirs; `nil` starts TLS right away. Not used for plaintext connections, including
    ///     the one that `prefer` makes after a refusal: there the driver talks first, or reads the greeting, as usual.
    ///   - applicationProtocol: For ALPN. Without a prelude, the server must accept it and `tls` must be `require` or stricter, as in
    ///     `sslnegotiation=direct`. With one, the server is only told.
    ///   - timeout: For the whole operation, including the second connection of `prefer`.
    ///   - bufferLimit: Largest single read, and the most that is kept in memory for the reader.
    ///
    /// `prefer` falls back to plaintext when the prelude says `refused`. Without a prelude, when the server answers something else
    /// than TLS, hangs up without an answer, or ignores the handshake for 3 seconds. Any other failure throws.
    public static func connect(to endpoint: HostPort, tls: TLSConfig, tlsServerName: String, prelude: (any StartTLSPrelude)? = nil,
                               applicationProtocol: String? = nil, timeout: Duration = .seconds(15),
                               bufferLimit: Int = defaultBufferLimit) async throws -> ByteStream {
        // Neither SNI nor certificates write the final dot of a fully qualified name.
        let serverName = tlsServerName.hasSuffix(".") ? String(tlsServerName.dropLast()) : tlsServerName
        let connector = Connector(endpoint: endpoint, tls: tls, serverName: serverName, prelude: prelude,
                                  applicationProtocol: applicationProtocol, timeout: timeout)
        let stream = ByteStream(try await connector.open(), bufferLimit: max(1, bufferLimit))
        stream.receiveIfNeeded()
        return stream
    }

    /// Opens a Unix socket, as the ones of Cloud SQL Auth Proxy (PG-2). It never leaves this Mac, so there is no TLS.
    ///
    /// - Parameter path: The whole path. For PostgreSQL it is `<folder>/.s.PGSQL.<port>`.
    public static func connect(toSocket path: String, timeout: Duration = .seconds(15), bufferLimit: Int = defaultBufferLimit) async throws -> ByteStream {
        let stream = ByteStream(try await Connector.openSocket(path, timeout: timeout), bufferLimit: max(1, bufferLimit))
        stream.receiveIfNeeded()
        return stream
    }

    private init(_ transport: Connector.Transport, bufferLimit: Int) {
        self.transport = transport
        self.bufferLimit = bufferLimit
    }

    // MARK: Using

    /// False once either side closed the connection, or it failed.
    public var isOpen: Bool { state.withLock { $0.end == nil } }

    /// Safe to call several times. Pending reads and writes throw.
    public func close() { finish(NetworkErrors.closedLocally) }

    public nonisolated(nonsending) func read(exactly count: Int) async throws -> Data {
        guard count >= 0 else { throw DBError.protocolViolation("The server sent an invalid length.") }
        guard count <= bufferLimit else {
            throw DBError.protocolViolation("The server sent a message of \(count) bytes; the limit is \(bufferLimit).")
        }
        return count == 0 ? Data() : try await read(.exactly(count))
    }

    /// Between 1 and `count` bytes, as soon as there is any. Throws at the end of the stream.
    public nonisolated(nonsending) func read(upTo count: Int) async throws -> Data {
        guard count > 0 else { throw DBError.protocolViolation("A read needs room for at least one byte.") }
        return try await read(.upTo(count))
    }

    /// One line without its CRLF. Fails once `maxLength` bytes arrive without a line end.
    public nonisolated(nonsending) func readLine(maxLength: Int) async throws -> Data {
        try await read(.line(maximum: min(max(0, maxLength), bufferLimit - 2)))
    }

    /// Returns when the system took the bytes. Concurrent writes do not interleave. A write that throws `cancelled` may
    /// still be sent, always whole.
    public nonisolated(nonsending) func write(_ data: Data) async throws {
        if let end = state.withLock({ $0.end }) { throw end }
        guard !Task.isCancelled else { throw DBError.cancelled }
        guard !data.isEmpty else { return }
        let sent = OneShot<Void>()
        transport.connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let error else { return sent.resolve(.success(())) }
            self?.finish(NetworkErrors.dropped(error))
            sent.resolve(.failure(self?.state.withLock { $0.end } ?? NetworkErrors.closedLocally))
        })
        try await sent.value()
    }

    // MARK: Reading

    private nonisolated(nonsending) func read(_ demand: Demand) async throws -> Data {
        guard !Task.isCancelled else { throw DBError.cancelled }
        if let result = state.withLock({ $0.reader == nil ? $0.satisfy(demand) : nil }) {
            receiveIfNeeded()
            return try result.get()
        }
        let id = state.withLock { state in
            state.lastReaderID += 1
            return state.lastReaderID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Data, DBError>? in
                    guard state.reader == nil else { return .failure(.protocolViolation("Two tasks read the same connection.")) }
                    // The cancellation handler may have run already; from here on it waits for this lock.
                    guard !Task.isCancelled else { return .failure(.cancelled) }
                    if let result = state.satisfy(demand) { return result }
                    state.reader = Reader(id: id, demand: demand, continuation: continuation)
                    return nil
                }
                if let result { continuation.resume(with: result) }
                receiveIfNeeded()
            }
        } onCancel: {
            let reader = state.withLock { state -> Reader? in
                guard state.reader?.id == id else { return nil }
                return state.reader.take()
            }
            reader?.continuation.resume(throwing: DBError.cancelled)
        }
    }

    private func receiveIfNeeded() {
        let isNeeded = state.withLock { state in
            guard state.end == nil, !state.isReceiving,
                  state.reader != nil || state.buffer.count < min(Self.readAhead, bufferLimit) else { return false }
            state.isReceiving = true
            return true
        }
        guard isNeeded else { return }
        transport.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumSegment) { [weak self] data, _, isComplete, error in
            self?.received(data, isComplete: isComplete, error: error)
        }
    }

    private func received(_ data: Data?, isComplete: Bool, error: NWError?) {
        let (reader, result) = state.withLock { state -> (Reader?, Result<Data, DBError>?) in
            state.isReceiving = false
            guard state.end == nil else { return (nil, nil) }
            if let data { state.buffer.append(data) }
            guard let reader = state.reader, let result = state.satisfy(reader.demand) else { return (nil, nil) }
            state.reader = nil
            return (reader, result)
        }
        if let reader, let result { reader.continuation.resume(with: result) }
        if let error {
            finish(NetworkErrors.dropped(error))
        } else if isComplete {
            finish(NetworkErrors.closedByServer)
        } else {
            receiveIfNeeded()
        }
    }

    /// The first reason wins. What was already received can still be read.
    private func finish(_ reason: DBError) {
        let reader = state.withLock { state -> Reader? in
            guard state.end == nil else { return nil }
            state.end = reason
            return state.reader.take()
        }
        transport.connection.cancel()
        reader?.continuation.resume(throwing: reason)
    }
}

private extension ByteStream.State {
    /// `nil` when more bytes are needed.
    mutating func satisfy(_ demand: ByteStream.Demand) -> Result<Data, DBError>? {
        switch demand {
        case .exactly(let count):
            if buffer.count >= count { return .success(buffer.take(count)) }
        case .upTo(let count):
            if buffer.count > 0 { return .success(buffer.takeSome(upTo: count)) }
        case .line(let maximum):
            if let length = buffer.lineLength() {
                guard length <= maximum else { return .failure(.protocolViolation("The server sent a line that is too long.")) }
                let line = buffer.take(length)
                _ = buffer.take(2)
                return .success(line)
            }
            if buffer.count > maximum + 1 { return .failure(.protocolViolation("The server sent a line that is too long.")) }
        }
        return end.map { .failure($0) }
    }
}
