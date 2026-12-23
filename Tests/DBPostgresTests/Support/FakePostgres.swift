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

    struct Settings: Sendable {
        var login = Login.trust
        var banner = "PostgreSQL 16.2 (Debian 16.2-1.pgdg120+2) on x86_64-pc-linux-gnu, compiled by gcc (Debian 12.2.0-14) 12.2.0, 64-bit"
        var parameters = ["server_version": "16.2 (Debian 16.2-1.pgdg120+2)", "server_encoding": "UTF8", "client_encoding": "UTF8",
                          "standard_conforming_strings": "on", "DateStyle": "ISO, MDY", "TimeZone": "Etc/UTC"]
        /// Speaks TLS after an SSLRequest. Without it, the answer is `sslAnswer`.
        var certificate: TestCertificate?
        var sslAnswer = Data("N".utf8)
        var secret: Data? = Data([0xDE, 0xAD, 0xBE, 0xEF])
        var enforcesReadOnly = true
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
        fileprivate var silentConnections = 0
        fileprivate var running: [Int: CancelFlag] = [:]
        fileprivate var connections: [NWConnection] = []
        fileprivate var lastProcessID = 4000
        /// The server broke none of them.
        var connectionsAreFine: Bool { drops == 0 }
        fileprivate var drops = 0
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

    init(_ settings: Settings = Settings(), answer: @escaping @Sendable (String) -> Reply = { _ in .command("OK") }) async throws {
        let parameters = NWParameters(tls: nil)
        if let certificate = settings.certificate {
            guard let identity = sec_identity_create(try certificate.identity()) else { throw TestFailure("no identity") }
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            parameters.defaultProtocolStack.applicationProtocols = [options, NWProtocolFramer.Options(definition: SSLRequestFramer.definition)]
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let recorder = Recorder()
        let queue = DispatchQueue(label: "FakePostgres")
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

/// One server process.
final class FakeBackend {
    private let connection: NWConnection
    private let index: Int
    private let settings: FakePostgres.Settings
    let record: FakePostgres.Recorder
    private let answer: @Sendable (String) -> Reply
    let cancelFlag = FakePostgres.CancelFlag()
    private var buffer = Data()

    private enum Block: Character { case idle = "I", open = "T", failed = "E" }
    private var block = Block.idle
    private var isReadOnly = false, isReadOnlyByDefault = false
    private var parameters: [String: String]
    private(set) var user = ""
    private(set) var database = ""

    init(connection: NWConnection, index: Int, settings: FakePostgres.Settings, record: FakePostgres.Recorder,
         answer: @escaping @Sendable (String) -> Reply) {
        self.connection = connection
        self.index = index
        self.settings = settings
        self.record = record
        self.answer = answer
        parameters = settings.parameters
    }

    // MARK: Transport

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func read(_ count: Int) async throws -> Data {
        while buffer.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) } else {
                        continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
                    }
                }
            }
            buffer.append(chunk)
            record.update { $0.received[index].append(chunk) }
        }
        defer { buffer = Data(buffer.dropFirst(count)) }
        return Data(buffer.prefix(count))
    }

    private func readInt32() async throws -> Int { Fields(try await read(4)).int32() }

    func readMessage() async throws -> (type: Character, body: Fields) {
        let type = Character(Unicode.Scalar(try await read(1)[0]))
        return (type, Fields(try await read(try await readInt32() - 4)))
    }

    // MARK: Start-up

    func serve() async throws {
        var length = try await readInt32()
        var code = try await readInt32()
        if code == 80877103, settings.certificate == nil {
            try await send(settings.sslAnswer)
            length = try await readInt32()
            code = try await readInt32()
        }
        if code == 80877102 {
            let processID = try await readInt32()
            let secret = try await read(length - 12)
            // “The server will process this request and then close the connection.” It says nothing.
            record.update { $0.cancelRequests.append((processID, secret)) }
            try await Task.sleep(for: settings.cancelDelay)
            return record.update { record in
                if secret == settings.secret, !settings.ignoresCancelRequests { record.running[processID]?.isRaised.store(true, ordering: .releasing) }
            }
        }
        guard code == 196608 else { throw TestFailure("protocol \(code)") }
        let startup = Fields(try await read(length - 8))
        var values: [String: String] = [:]
        while case let name = startup.string(), !name.isEmpty { values[name] = startup.string() }
        user = values["user"] ?? ""
        database = values["database"] ?? user
        record.update { $0.startups.append(values) }

        try await send(settings.preamble)
        try await logIn()
        try await send(Bytes.message("R", Bytes().int32(0)))
        for (name, value) in parameters.sorted(by: { $0.key < $1.key }) { try await send(Bytes.message("S", Bytes().string(name).string(value))) }
        if let secret = settings.secret {
            let processID = record.update { record in
                record.lastProcessID += 1
                record.running[record.lastProcessID] = cancelFlag
                return record.lastProcessID
            }
            try await send(Bytes.message("K", Bytes().int32(processID).raw(secret)))
        }
        try await sendReady()
        try await runCommands()
    }

    private func logIn() async throws {
        switch settings.login {
        case .trust: return
        case .custom(let exchange): return try await exchange(self)
        case .cleartext(let password):
            try await send(Bytes.message("R", Bytes().int32(3)))
            try await checkPassword(password)
        case .md5(let password):
            let salt = Data([0x01, 0x02, 0x03, 0x04])
            try await send(Bytes.message("R", Bytes().int32(5).raw(salt)))
            try await checkPassword(FakeCredentials.md5(password: password, user: user, salt: salt))
        case .scram(let password, let mechanisms):
            try await FakeCredentials.scram(password: password, mechanisms: mechanisms, on: self)
        }
    }

    private func checkPassword(_ expected: String) async throws {
        let (type, body) = try await readMessage()
        guard type == "p", body.string() == expected else { try await rejectLogin(); throw TestFailure("wrong password") }
    }

    func rejectLogin() async throws {
        try await sendError(code: "28P01", message: "password authentication failed for user \"\(user)\"", severity: "FATAL")
    }

    // MARK: Commands

    private func runCommands() async throws {
        var statement = "", portal: Portal?
        // “The backend issues ErrorResponse, then reads and discards messages until a Sync is reached.”
        var isSkipping = false
        while true {
            let (type, body) = try await readMessage()
            cancelFlag.isRaised.store(false, ordering: .releasing)
            if index < record.current.silentConnections { continue }
            switch type {
            case "X":
                record.update { $0.terminations += 1 }
                return
            case "Q":
                try await simpleQuery(body.string())
            case "F":
                try await callFunction(body)
                try await sendReady()
            case "S":
                isSkipping = false
                try await sendReady()
            // “Any subsequent CopyData, CopyDone, or CopyFail messages issued by the frontend will simply be dropped.”
            case "d", "c", "f": continue
            case _ where isSkipping: continue
            case "P":
                _ = body.string()
                statement = body.string()
                let count = Self.split(statement).count
                if count > 1 {
                    try await sendError(code: "42601", message: "cannot insert multiple commands into a prepared statement")
                    isSkipping = true
                } else if case .error(let code, let message, let extra)? = count == 1 ? outcome(of: statement, isExtended: true) : nil {
                    try await sendError(code: code, message: message, extra: extra)
                    isSkipping = true
                } else {
                    try await send(Bytes.message("1"))
                }
                portal = nil
            case "B":
                // Portal, statement, parameter formats, parameters, and result formats: none, or 0 (text) for each.
                guard body.string().isEmpty, body.string().isEmpty, body.int16() == 0, body.int16() == 0,
                      (0..<body.int16()).allSatisfy({ _ in body.int16() == 0 }) else { throw TestFailure("bind") }
                portal = Portal(reply: Self.split(statement).isEmpty ? nil : outcome(of: statement, isExtended: true, isRecorded: false))
                try await send(Bytes.message("2"))
            case "D":
                guard body.byte() == "P" else { throw TestFailure("describe") }
                try await send(portal?.columns.map(Self.rowDescription) ?? Bytes.message("n"))
            case "E":
                _ = body.string()
                isSkipping = try await !execute(&portal, maximumRows: body.int32())
            case "C":
                portal = nil
                try await send(Bytes.message("3"))
            default:
                throw TestFailure("unexpected message \(type)")
            }
            if isSkipping, block == .open { block = .failed }
        }
    }

    /// “Execution of the Query message stops at the first error”.
    private func simpleQuery(_ text: String) async throws {
        let statements = Self.split(text)
        if statements.isEmpty { try await send(Bytes.message("I")) }
        for statement in statements {
            let reply = outcome(of: statement, isExtended: false)
            if let columns = Portal(reply: reply).columns { try await send(Self.rowDescription(columns)) }
            guard try await run(reply, maximumRows: 0) else {
                if block == .open { block = .failed }
                break
            }
        }
        try await sendReady()
    }

    /// False when the statement failed.
    private func execute(_ portal: inout Portal?, maximumRows: Int) async throws -> Bool {
        guard let reply = portal?.reply else {
            try await send(Bytes.message("I"))
            return true
        }
        return try await run(reply, maximumRows: maximumRows)
    }

    private func run(_ reply: Reply, maximumRows: Int) async throws -> Bool {
        switch reply {
        case .rows(_, let rows, let tag):
            let isCut = maximumRows > 0 && rows.count >= maximumRows
            let sent = isCut ? rows.prefix(maximumRows) : rows[...]
            for start in stride(from: 0, to: sent.count, by: 500) {
                try await send(sent[start..<min(start + 500, sent.count)].reduce(into: Data()) { $0 += Self.dataRow($1) })
            }
            try await send(isCut ? Bytes.message("s") : Bytes.message("C", Bytes().string(tag ?? "SELECT \(rows.count)")))
        case .endlessRows(_, let row):
            if maximumRows > 0 {
                for _ in 0..<maximumRows { try await send(Self.dataRow(row)) }
                try await send(Bytes.message("s"))
                return true
            }
            // Large, so that the client always finds more of it waiting.
            let batch = Data(repeatElement(Self.dataRow(row), count: 5000).joined())
            while !cancelFlag.isRaised.load(ordering: .acquiring) {
                try await send(batch)
                record.update { $0.batches += 1 }
            }
            return try await sendCancelled()
        case .rowsThenError(_, let rows, let code, let message):
            for row in rows { try await send(Self.dataRow(row)) }
            try await sendError(code: code, message: message)
            return false
        case .command(let tag):
            try await send(Bytes.message("C", Bytes().string(tag)))
        case .error(let code, let message, let extra):
            try await sendError(code: code, message: message, extra: extra)
            return false
        case .notices(let count, let tag):
            for number in 0..<count {
                try await send(Bytes.message("N", Self.report(["S": "NOTICE", "V": "NOTICE", "C": "00000", "M": "step \(number)"])))
            }
            try await send(Bytes.message("C", Bytes().string(tag)))
        case .working:
            while !cancelFlag.isRaised.load(ordering: .acquiring) { try await Task.sleep(for: .milliseconds(2)) }
            return try await sendCancelled()
        case .commandAfter(let duration, let tag):
            let end = ContinuousClock.now + duration
            while .now < end {
                if cancelFlag.isRaised.load(ordering: .acquiring) { return try await sendCancelled() }
                try await Task.sleep(for: .milliseconds(2))
            }
            try await send(Bytes.message("C", Bytes().string(tag)))
        case .copyIn:
            return try await copyIn()
        case .copyOut(let rows, let tag):
            try await send(Bytes.message("H", Bytes().int8(0).int16(1).int16(0)))
            for start in stride(from: 0, to: rows, by: 100) {
                if cancelFlag.isRaised.load(ordering: .acquiring) { return try await sendCancelled() }
                try await send((start..<min(start + 100, rows)).map { Bytes.message("d", Bytes().raw(Data("\($0)\n".utf8))) }.reduce(Data(), +))
            }
            try await send(Bytes.message("c") + Bytes.message("C", Bytes().string(tag)))
        case .copyRows(let limit, let code, let message, let context):
            return try await copyRows(failsAfter: limit, code: code, message: message, context: context)
        case .copyData(let rows, let tag):
            try await send(Bytes.message("H", Bytes().int8(0).int16(1).int16(0)))
            for row in rows { try await send(Bytes.message("d", Bytes().raw(row))) }
            try await send(Bytes.message("c") + Bytes.message("C", Bytes().string(tag)))
        case .hangUp:
            record.update { $0.drops += 1 }
            // Closed by whoever called `serve`. `forceCancel` sometimes tells the client nothing, which then takes a minute to notice.
            throw TestFailure("hung up")
        case .fatal(let code, let message):
            try await sendError(code: code, message: message, severity: "FATAL")
            throw TestFailure("fatal")
        case .raw(let data):
            try await send(data)
        }
        return true
    }

    /// “The backend will ignore Flush and Sync messages received during copy-in mode. Receipt of any other non-copy message type
    /// constitutes an error that will abort the copy-in state.”
    private func copyIn() async throws -> Bool {
        try await send(Bytes.message("G", Bytes().int8(0).int16(1).int16(0)))
        while true {
            let (type, body) = try await readMessage()
            switch type {
            case "d", "H", "S": continue
            case "c":
                try await send(Bytes.message("C", Bytes().string("COPY 0")))
                return true
            case "f":
                try await sendError(code: "57014", message: "COPY from stdin failed: \(body.string())")
                return false
            default:
                try await sendError(code: "08P01", message: "unexpected message type during COPY from stdin")
                return false
            }
        }
    }

    // MARK: Statements that every server knows

    private func outcome(of statement: String, isExtended: Bool, isRecorded: Bool = true) -> Reply {
        let text = Self.split(statement).first ?? ""
        if isRecorded { record.update { $0.statements.append((isExtended ? "P:" : "") + text) } }
        let words = text.uppercased().split(separator: " ")
        switch (words.first, words.dropFirst().first) {
        case ("BEGIN", _):
            block = .open
            isReadOnly = text.uppercased().contains("READ ONLY") && settings.enforcesReadOnly
            return .command("BEGIN")
        case ("COMMIT", _) where settings.commit != nil && block == .open:
            block = .idle
            return settings.commit ?? .command("COMMIT")
        case ("COMMIT", _):
            defer { block = .idle; isReadOnly = false }
            return .command(block == .failed ? "ROLLBACK" : "COMMIT")
        case ("ROLLBACK", "TO"):
            block = .open
            return .command("ROLLBACK")
        case ("ROLLBACK", _):
            defer { block = .idle; isReadOnly = false }
            return .command("ROLLBACK")
        case _ where block == .failed:
            return .error(code: "25P02", message: "current transaction is aborted, commands ignored until end of transaction block")
        case ("CALL", "COMMITS()"):
            block = .idle
            return .command("CALL")
        case ("SAVEPOINT", _), ("RELEASE", _): return .command(String(words[0]))
        case ("SET", "CLIENT_ENCODING"):
            let value = text.split(separator: "'").dropFirst().first.map(String.init) ?? ""
            return .raw(Bytes.message("S", Bytes().string("client_encoding").string(value)) + Bytes.message("C", Bytes().string("SET")))
        case ("SET", "STANDARD_CONFORMING_STRINGS") where words.count == 4:
            let value = words[3] == "OFF" ? "off" : "on"
            guard parameters.updateValue(value, forKey: "standard_conforming_strings") != value else { return .command("SET") }
            return .raw(Bytes.message("S", Bytes().string("standard_conforming_strings").string(value)) + Bytes.message("C", Bytes().string("SET")))
        case ("SET", "SESSION") where text.uppercased().hasSuffix("TRANSACTION READ ONLY"):
            isReadOnlyByDefault = settings.enforcesReadOnly
            return .command("SET")
        case ("SHOW", "DEFAULT_TRANSACTION_READ_ONLY"):
            return .rows([FakeColumn("default_transaction_read_only", 25)], [[isReadOnlyByDefault ? "on" : "off"]], tag: "SHOW")
        case ("DISCARD", "ALL"):
            isReadOnlyByDefault = false
            return .command("DISCARD ALL")
        case ("SET", _): return .command("SET")
        case ("SHOW", "TRANSACTION_READ_ONLY"): return .rows([FakeColumn("transaction_read_only", 25)], [[isReadOnly ? "on" : "off"]], tag: "SHOW")
        case ("SHOW", "STANDARD_CONFORMING_STRINGS"):
            return .rows([FakeColumn("standard_conforming_strings", 25)], [[parameters["standard_conforming_strings"]]], tag: "SHOW")
        case ("INSERT", _) where isReadOnly, ("UPDATE", _) where isReadOnly, ("DELETE", _) where isReadOnly:
            return .error(code: "25006", message: "cannot execute \(words[0]) in a read-only transaction")
        case _ where text == "SELECT pg_catalog.version(), current_database()":
            return .rows([FakeColumn("version", 25), FakeColumn("current_database", 19)], [[settings.banner, database]])
        default: return answer(text)
        }
    }

    /// Good enough for tests: no statement in them has a semicolon inside a string.
    private static func split(_ text: String) -> [String] {
        text.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    // MARK: Messages

    private struct Portal {
        var reply: Reply?
        var columns: [FakeColumn]? {
            switch reply {
            case .rows(let columns, _, _), .endlessRows(let columns, _), .rowsThenError(let columns, _, _, _): columns
            default: nil
            }
        }
    }

    private func sendReady() async throws { try await send(Bytes.message("Z", Bytes().byte(block.rawValue))) }

    func sendCancelled() async throws -> Bool {
        try await sendError(code: "57014", message: "canceling statement due to user request")
        return false
    }

    func sendError(code: String, message: String, severity: String = "ERROR", extra: [Character: String] = [:]) async throws {
        let fields: [Character: String] = ["S": severity, "V": severity, "C": code, "M": message, "F": "postgres.c", "L": "1", "R": "test"]
        try await send(Bytes.message("E", Self.report(fields.merging(extra) { $1 })))
    }

    static func report(_ fields: [Character: String]) -> Bytes {
        fields.reduce(Bytes()) { $0.byte($1.key).string($1.value) }.int8(0)
    }

    static func rowDescription(_ columns: [FakeColumn]) -> Data {
        Bytes.message("T", columns.reduce(Bytes().int16(columns.count)) { bytes, column in
            bytes.string(column.name).int32(0).int16(0).int32(column.type).int16(-1).int32(column.modifier).int16(column.format)
        })
    }

    static func dataRow(_ values: [String?]) -> Data {
        Bytes.message("D", values.reduce(Bytes().int16(values.count)) { bytes, value in
            guard let value else { return bytes.int32(-1) }
            return bytes.int32(value.utf8.count).raw(Data(value.utf8))
        })
    }
}
