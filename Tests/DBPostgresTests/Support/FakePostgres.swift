import Foundation
import Network
import Security
import Synchronization

struct FakeColumn: Sendable {
    var name: String
    var type: Int
    var modifier = -1
    /// 0 text, 1 binary.
    var format = 0
    init(_ name: String, _ type: Int, modifier: Int = -1, format: Int = 0) {
        self.name = name
        self.type = type
        self.modifier = modifier
        self.format = format
    }
}

/// What a statement does in the fake server.
enum Reply: Sendable {
    case rows([FakeColumn], [[String?]], tag: String? = nil)
    /// Rows without end, until someone cancels.
    case endlessRows([FakeColumn], [String?])
    case rowsThenError([FakeColumn], [[String?]], code: String, message: String)
    case command(String)
    case error(code: String, message: String, extra: [Character: String] = [:])
    case notices(Int, then: String)
    /// Works without a sign until someone cancels.
    case working
    /// Works for a while and completes, unless someone cancels first.
    case commandAfter(Duration, tag: String)
    case copyIn
    /// Keeps the rows in the record. With `failsAfter`, does not accept what comes after that many bytes.
    case copyRows(failsAfter: Int? = nil, code: String = "22P02", message: String = "", context: String = "")
    case copyOut(rows: Int, tag: String)
    /// As they are, each one in a message.
    case copyData([Data], tag: String)
    /// The connection breaks with the statement half done.
    case hangUp
    case fatal(code: String, message: String)
    /// Bytes as they are, in place of any answer.
    case raw(Data)
}

/// A server written from the PostgreSQL documentation, chapters “Message Flow” and “Message Formats”, never from the client under
/// test. `LibpqInteropTests` checks it against libpq.
final class FakePostgres: Sendable {
    enum Login: Sendable {
        case trust
        case cleartext(password: String)
        case md5(password: String)
        case scram(password: String, mechanisms: [String] = ["SCRAM-SHA-256"])
        case custom(@Sendable (FakeBackend) async throws -> Void)
    }

    /// What is between the client and the server.
    enum Front: Sendable {
        case none
        /// Gives keys of its own, and each client has a session.
        case proxy
        /// The clients share one session.
        case transactionPooler
    }

    struct Settings: Sendable {
        var login = Login.trust
        var banner = "PostgreSQL 16.2 (Debian 16.2-1.pgdg120+2) on x86_64-pc-linux-gnu, compiled by gcc (Debian 12.2.0-14) 12.2.0, 64-bit"
        var parameters = ["server_version": "16.2 (Debian 16.2-1.pgdg120+2)", "server_encoding": "UTF8", "client_encoding": "UTF8",
                          "standard_conforming_strings": "on", "DateStyle": "ISO, MDY", "TimeZone": "Etc/UTC"]
        /// Speaks TLS after an SSLRequest. Without it, the answer is `sslAnswer`.
        var certificate: TestCertificate?
        /// Speaks TLS from the first byte, and nothing else.
        var startsWithTLS = false
        /// Takes no connection without a certificate of the client.
        var asksForCertificate = false
        /// Of the certificate that the server thinks that it has. Somebody in the middle has another one.
        var endPoint: Data?
        /// As PgBouncer, refuses the parameters of the startup message that are not these.
        var knownParameters: Set<String>?
        var front = Front.none
        var sslAnswer = Data("N".utf8)
        var secret: Data? = Data([0xDE, 0xAD, 0xBE, 0xEF])
        var enforcesReadOnly = true
        /// A standby, or a server where every transaction starts like that.
        var isReadOnlyByNature = false
        /// What a COMMIT does, when it does not work as usual.
        var commit: Reply?
        var ignoresCancelRequests = false
        /// How long a cancel request takes to reach the other process.
        var cancelDelay = Duration.zero
        /// Sent before AuthenticationOk.
        var preamble = Data()
    }

    struct Record: Sendable {
        /// Every statement in the order it was run, `P:` before the ones that came through the extended protocol.
        var statements: [String] = []
        var startups: [[String: String]] = []
        var cancelRequests: [(processID: Int, secret: Data)] = []
        /// What each client connection sent, in order.
        var received: [Data] = []
        var terminations = 0
        /// Of the logins with SCRAM.
        var mechanisms: [String] = [], bindingHeaders: [String] = []
        /// DER, for each connection that showed one.
        var clientCertificates: [Data] = []
        /// Rows that arrived through `copyRows`, by statement.
        var copied: [Data] = []
        /// Written through function calls, by their number.
        var largeObjects: [Int: Data] = [:]
        /// Of the rows.
        var largestPiece = 0
        /// Batches of `endlessRows` that somebody took.
        var batches = 0
        /// The connections of now stop answering; new ones work.
        var isSilent = false { didSet { silentConnections = received.count } }
        var silentConnections = 0
        var running: [Int: CancelFlag] = [:]
        var connections: [NWConnection] = []
        var lastProcessID = 4000
        /// The server broke none of them.
        var connectionsAreFine: Bool { drops == 0 }
        var drops = 0
    }

    final class CancelFlag: Sendable { let isRaised = Atomic(false) }

    let port: Int
    let settings: Settings
    let answer: @Sendable (String) -> Reply
    let record: Recorder
    private let listener: NWListener

    final class Recorder: Sendable {
        private let state = Mutex(Record())
        func update<Value: Sendable>(_ change: (inout Record) -> Value) -> Value { state.withLock { change(&$0) } }
        var current: Record { state.withLock { $0 } }
    }

    var statements: [String] { record.current.statements }

    /// - Parameter socket: Path of a Unix socket, instead of a port.
    init(_ settings: Settings = Settings(), socket: String? = nil, answer: @escaping @Sendable (String) -> Reply = { _ in .command("OK") }) async throws {
        let parameters = NWParameters(tls: nil)
        let recorder = Recorder()
        let queue = DispatchQueue(label: "FakePostgres")
        if let certificate = settings.certificate {
            guard let identity = sec_identity_create(try certificate.identity()) else { throw TestFailure("no identity") }
            let options = NWProtocolTLS.Options(), security = options.securityProtocolOptions
            sec_protocol_options_set_local_identity(security, identity)
            if settings.startsWithTLS { sec_protocol_options_add_tls_application_protocol(security, "postgresql") }
            if settings.asksForCertificate {
                sec_protocol_options_set_peer_authentication_required(security, true)
                sec_protocol_options_set_verify_block(security, { _, trust, complete in
                    let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
                    if let leaf = chain?.first { recorder.update { $0.clientCertificates.append(SecCertificateCopyData(leaf) as Data) } }
                    complete(chain?.isEmpty == false)
                }, queue)
            }
            parameters.defaultProtocolStack.applicationProtocols = [options] + (settings.startsWithTLS ? [] : [NWProtocolFramer.Options(definition: SSLRequestFramer.definition)])
        }
        parameters.requiredLocalEndpoint = socket.map { .unix(path: $0) } ?? .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.settings = settings
        self.answer = answer
        self.listener = listener
        record = recorder
        listener.newConnectionHandler = { connection in
            let index = recorder.update { record in
                record.connections.append(connection)
                record.received.append(Data())
                return record.received.count - 1
            }
            connection.start(queue: queue)
            Task {
                let backend = FakeBackend(connection: connection, index: index, settings: settings, record: recorder, answer: answer)
                do { try await backend.serve() } catch {}
                connection.cancel()
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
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
    }

    deinit {
        listener.cancel()
        dropConnections()
    }

    func dropConnections() {
        for connection in record.update({ record in
            defer { record.connections = [] }
            return record.connections
        }) { connection.forceCancel() }
    }
}
