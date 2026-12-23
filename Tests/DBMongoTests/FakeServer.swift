import DBCore
import DBLanguage
import Foundation
import Network
import Security
import Synchronization
@testable import DBMongo

/// A loopback server that speaks `OP_MSG`, written from
/// https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/ and not from the client: it has its own framing
/// and rejects whatever the page does not allow. Documents use `BSONDecoder`, which `BSONVectors` tests.
final class FakeServer: Sendable {
    /// What to do with one command.
    enum Action: Sendable {
        case reply(MongoDocument)
        /// Bytes instead of a well formed message; `{id}` is the request they answer.
        case raw(@Sendable (_ requestID: Int32) -> [UInt8])
        case hangUp
        /// No answer, and the connection stays open.
        case ignore
    }

    struct Request: Sendable {
        /// Zero-based, in the order the server accepted them.
        let connection: Int
        let command: MongoDocument
        /// What came in document sequences, byte by byte. `command` has the documents too, as the server sees them.
        var sequences: [String: [UInt8]] = [:]
        var name: String { command.first?.key ?? "" }
        var database: String { command["$db"]?.stringValue ?? "" }
    }

    typealias Handler = @Sendable (Request) async -> Action

    let port: Int
    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }
    /// Without the handshake, which every connection repeats.
    var commands: [MongoDocument] { requests.filter { !["isMaster", "hello", "buildInfo", "saslStart", "saslContinue", "authenticate", "connectionStatus"].contains($0.name) }.map(\.command) }
    var requests: [Request] { shared.log.withLock { $0 } }
    var protocolErrors: [String] { shared.errors.withLock { $0 } }
    var connectionCount: Int { shared.connections.withLock { $0.count } }
    /// In DER, the ones that clients showed.
    var clientCertificates: [Data] { shared.certificates.withLock { $0 } }

    private let listener: NWListener
    private let shared: Shared

    private final class Shared: Sendable {
        let log = Mutex<[Request]>([])
        let errors = Mutex<[String]>([])
        let connections = Mutex<[NWConnection]>([])
        let certificates = Mutex<[Data]>([])
    }

    /// - Parameter identity: With one, the server uses TLS and asks for a certificate. Any one is good.
    init(identity: SecIdentity? = nil, _ handler: @escaping Handler) async throws {
        let shared = Shared(), queue = DispatchQueue(label: "FakeServer")
        let parameters = NWParameters(tls: identity.map { Self.tls($0, shared, queue) })
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            let index = shared.connections.withLock { $0.append(connection); return $0.count - 1 }
            connection.start(queue: queue)
            Task { await Self.serve(connection, index, shared, handler) }
        }
        port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener?.port?.rawValue ?? 0))
                case .failed(let error), .waiting(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        self.shared = shared
        Self.running.withLock { $0.append(self) }
    }

    private static func tls(_ identity: SecIdentity, _ shared: Shared, _ queue: DispatchQueue) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        guard let identity = sec_identity_create(identity) else { return options }
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
        sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, true)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate] ?? []
            shared.certificates.withLock { $0 = chain.map { SecCertificateCopyData($0) as Data } }
            complete(!chain.isEmpty)
        }, queue)
        return options
    }

    /// Servers live until the tests end: a session does not keep its server.
    private static let running = Mutex<[FakeServer]>([])

    func stop() {
        listener.cancel()
        dropConnections()
    }

    func dropConnections() { shared.connections.withLock { $0.forEach { $0.forceCancel() } } }

    // MARK: Protocol

    private static func serve(_ connection: NWConnection, _ index: Int, _ shared: Shared, _ handler: Handler) async {
        while let header = await connection.receive(16) {
            // MsgHeader: messageLength, requestID, responseTo, opCode; little-endian int32.
            let length = int32(header, 0), requestID = int32(header, 4), responseTo = int32(header, 8), opCode = int32(header, 12)
            guard opCode == 2013, responseTo == 0, length > 21, length <= 48_000_000, let rest = await connection.receive(Int(length) - 16) else {
                shared.errors.withLock { $0.append("bad header") }
                return connection.cancel()
            }
            guard let request = Self.request(rest, index) else {
                shared.errors.withLock { $0.append("bad message") }
                return connection.cancel()
            }
            shared.log.withLock { $0.append(request) }
            switch await handler(request) {
            case .reply(let document):
                guard let message = try? Self.message(document, responseTo: requestID) else { return connection.cancel() }
                connection.send(message)
            case .raw(let bytes): connection.send(bytes(requestID))
            case .hangUp: return connection.cancel()
            case .ignore: break
            }
        }
    }

    /// flagBits, which this client never uses, a body section (kind 0) with one document, and maybe document sequences (kind 1), each one
    /// with its size, which includes itself, a name and the documents.
    private static func request(_ bytes: [UInt8], _ connection: Int) -> Request? {
        guard int32(bytes, 0) == 0, bytes[4] == 0, case let end = 5 + Int(int32(bytes, 5)), end <= bytes.count, end >= 10,
              var command = try? BSONDecoder.document(bytes[5..<end]), command["$db"]?.stringValue?.isEmpty == false else { return nil }
        var sequences: [String: [UInt8]] = [:], position = end
        while position < bytes.count {
            guard bytes[position] == 1, position + 5 <= bytes.count, case let end = position + 1 + Int(int32(bytes, position + 1)), end <= bytes.count,
                  let nameEnd = bytes[(position + 5)..<end].firstIndex(of: 0) else { return nil }
            let name = String(decoding: bytes[(position + 5)..<nameEnd], as: UTF8.self)
            guard command[name] == nil else { return nil }
            var documents: [MongoValue] = [], start = nameEnd + 1
            while start < end {
                guard start + 4 <= end, case let size = Int(int32(bytes, start)), size >= 5, start + size <= end,
                      let document = try? BSONDecoder.document(bytes[start..<start + size]) else { return nil }
                documents.append(.document(document))
                start += size
            }
            command[name] = .array(documents)
            sequences[name] = Array(bytes[(nameEnd + 1)..<end])
            position = end
        }
        guard Set(command.map(\.key)).count == command.count else { return nil }
        return Request(connection: connection, command: command, sequences: sequences)
    }

    /// A reply with a single body section.
    static func message(_ document: MongoDocument, responseTo: Int32, flags: Int32 = 0) throws -> [UInt8] {
        let body = try BSONEncoder.encode(document)
        return [Int32(16 + 4 + 1 + body.count), 4242, responseTo, 2013, flags].flatMap(littleEndian) + [0] + body
    }

    static func littleEndian(_ number: Int32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) } }

    private static func int32(_ bytes: [UInt8], _ offset: Int) -> Int32 {
        (0..<4).reduce(0) { $0 | Int32(bytes[offset + $1]) << Int32($1 * 8) }
    }
}

private extension NWConnection {
    func send(_ bytes: [UInt8]) { send(content: Data(bytes), completion: .contentProcessed { _ in }) }

    /// `nil` at the end of the stream.
    func receive(_ count: Int) async -> [UInt8]? {
        await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                continuation.resume(returning: data.flatMap { $0.count == count ? [UInt8]($0) : nil })
            }
        }
    }
}
