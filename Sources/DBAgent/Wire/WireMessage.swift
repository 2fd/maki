import DBCore
import Foundation

/// Version of everything in this folder. A change that an older reader would misunderstand needs a new number.
///
/// 2: dumps and restores, whose requests come with an open file.
/// 3: services, and what a statement reads.
/// 4: `noTransaction`. An older app would not say it to the user.
let wireVersion = 4

// Every message is a JSON object with a `type`. The rest of the fields are next to it.
private enum TypeKey: String, CodingKey { case type }

private struct Hello: Codable { var version: Int }

/// Client → server: `hello`, then one request. The one of a dump or a restore comes with exactly one descriptor (`SCM_RIGHTS`), open
/// for writing or for reading, and the rest with none.
enum ClientMessage: Codable, Sendable {
    case hello(version: Int)
    case request(AgentRequest)

    private enum Kind: String, Codable { case hello, status, connections, query, schema, dump, restore }

    private struct Job: Codable {
        var connection: String
        var statement: String?
        var object: String?
        var database: String?
        var reason: String?
        var rowLimit: Int?
        var timeoutSeconds: Double?
        var format: DumpFormat?
        var objects: [String]?
        var content: DumpContent?
        var replacesExisting: Bool?
        var skipsOwnership: Bool?
        var noTransaction: Bool?
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TypeKey.self)
        switch self {
        case .hello(let version):
            try container.encode(Kind.hello, forKey: .type)
            try Hello(version: version).encode(to: encoder)
        case .request(.status):
            try container.encode(Kind.status, forKey: .type)
        case .request(.connections):
            try container.encode(Kind.connections, forKey: .type)
        case .request(.run(let job)):
            var fields = Job(connection: job.connection, database: job.database, reason: job.reason, rowLimit: job.rowLimit,
                             timeoutSeconds: job.timeout.map { $0 / .seconds(1) })
            switch job.operation {
            case .query(let statement):
                try container.encode(Kind.query, forKey: .type)
                fields.statement = statement
                if !job.usesTransaction { fields.noTransaction = true }
            case .schema(let object):
                try container.encode(Kind.schema, forKey: .type)
                fields.object = object
            case .dump(let format, let objects, let content):
                try container.encode(Kind.dump, forKey: .type)
                (fields.format, fields.objects, fields.content) = (format, objects, content)
            case .restore(let options):
                try container.encode(Kind.restore, forKey: .type)
                (fields.replacesExisting, fields.skipsOwnership) = (options.replacesExisting, options.skipsOwnership)
            }
            try fields.encode(to: encoder)
        }
    }

    init(from decoder: any Decoder) throws {
        let kind = try decoder.container(keyedBy: TypeKey.self).decode(Kind.self, forKey: .type)
        switch kind {
        case .hello: self = .hello(version: try Hello(from: decoder).version)
        case .status: self = .request(.status)
        case .connections: self = .request(.connections)
        case .query, .schema, .dump, .restore:
            let fields = try Job(from: decoder)
            let timeout = try fields.timeoutSeconds.map { seconds in
                guard let timeout = Duration(wireSeconds: seconds) else { throw AgentError(.malformedRequest, "The timeout is not valid.") }
                return timeout
            }
            let operation: AgentJob.Operation
            switch kind {
            case .dump: operation = .dump(format: fields.format, objects: fields.objects, content: fields.content ?? .structureAndData)
            case .restore:
                let usual = RestoreOptions()
                operation = .restore(RestoreOptions(replacesExisting: fields.replacesExisting ?? usual.replacesExisting,
                                                    skipsOwnership: fields.skipsOwnership ?? usual.skipsOwnership))
            case .schema: operation = .schema(object: fields.object)
            default:
                guard let statement = fields.statement else { throw AgentError(.malformedRequest, "The request has no statement.") }
                operation = .query(statement: statement)
            }
            self = .request(.run(AgentJob(connection: fields.connection, operation: operation, database: fields.database, reason: fields.reason,
                                          rowLimit: fields.rowLimit ?? AgentJob.defaultRowLimit, timeout: timeout, usesTransaction: fields.noTransaction != true)))
        }
    }
}

/// Server → client: `hello`, any number of `progress`, and one reply or `error`.
enum ServerMessage: Codable, Sendable {
    case hello(version: Int)
    /// `limit` is the longest time until the next message, so that a client never waits for an app that hangs.
    case progress(AgentProgress, limit: Duration)
    case reply(AgentReply)
    case error(AgentError)

    private enum Kind: String, Codable { case hello, progress, status, connections, result, transfer, error }
    fileprivate struct Progress: Codable {
        enum Phase: String, Codable { case readingFile, waitingForUnlock, waitingForApproval, estimating, connecting, running, transferring }
        var phase: Phase
        var limitSeconds: Double
        var current: String?
        var completedObjects: Int?
        var totalObjects: Int?
        var bytes: Int64?
        var totalBytes: Int64?
    }
    private struct Connections: Codable { var connections: [AgentConnection] }
    private struct Results: Codable { var results: [WireResultSet]; var notes: [String] }
    private struct Failure: Codable {
        struct Server: Codable { var message: String; var code: String?; var detail: String?; var hint: String?; var position: Int? }
        var code: String
        var message: String
        var reasons: [String]
        var server: Server?
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TypeKey.self)
        switch self {
        case .hello(let version):
            try container.encode(Kind.hello, forKey: .type)
            try Hello(version: version).encode(to: encoder)
        case .progress(let phase, let limit):
            try container.encode(Kind.progress, forKey: .type)
            try Progress(phase, limit: limit).encode(to: encoder)
        case .reply(.status(let status)):
            try container.encode(Kind.status, forKey: .type)
            try status.encode(to: encoder)
        case .reply(.connections(let connections)):
            try container.encode(Kind.connections, forKey: .type)
            try Connections(connections: connections).encode(to: encoder)
        case .reply(.result(let result)):
            try container.encode(Kind.result, forKey: .type)
            try Results(results: result.results.map(WireResultSet.init), notes: result.notes).encode(to: encoder)
        case .reply(.transfer(let transfer)):
            try container.encode(Kind.transfer, forKey: .type)
            try transfer.encode(to: encoder)
        case .error(let error):
            try container.encode(Kind.error, forKey: .type)
            let server = error.server.map {
                Failure.Server(message: $0.message, code: $0.code, detail: $0.detail, hint: $0.hint, position: $0.position)
            }
            try Failure(code: error.code.rawValue, message: error.message, reasons: error.reasons, server: server).encode(to: encoder)
        }
    }

    init(from decoder: any Decoder) throws {
        switch try decoder.container(keyedBy: TypeKey.self).decode(Kind.self, forKey: .type) {
        case .hello:
            self = .hello(version: try Hello(from: decoder).version)
        case .progress:
            let fields = try Progress(from: decoder)
            guard let limit = Duration(wireSeconds: fields.limitSeconds) else { throw AgentError(.malformedRequest, "The time limit is not valid.") }
            self = .progress(fields.progress, limit: limit)
        case .status:
            self = .reply(.status(try AgentStatus(from: decoder)))
        case .connections:
            self = .reply(.connections(try Connections(from: decoder).connections))
        case .result:
            let fields = try Results(from: decoder)
            self = .reply(.result(AgentResult(results: try fields.results.map { try $0.result() }, notes: fields.notes)))
        case .transfer:
            self = .reply(.transfer(try AgentTransfer(from: decoder)))
        case .error:
            let fields = try Failure(from: decoder)
            let server = fields.server.map {
                ServerError(message: $0.message, code: $0.code, detail: $0.detail, hint: $0.hint, position: $0.position)
            }
            // A newer app may send a code that this client does not know.
            self = .error(AgentError(AgentErrorCode(rawValue: fields.code) ?? .internalError, fields.message, reasons: fields.reasons, server: server))
        }
    }
}

private extension ServerMessage.Progress {
    init(_ progress: AgentProgress, limit: Duration) {
        phase = switch progress {
        case .readingFile: .readingFile
        case .waitingForUnlock: .waitingForUnlock
        case .waitingForApproval: .waitingForApproval
        case .estimating: .estimating
        case .connecting: .connecting
        case .running: .running
        case .transferring: .transferring
        }
        limitSeconds = limit / .seconds(1)
        guard case .transferring(let transfer) = progress else { return }
        (current, completedObjects, totalObjects, bytes, totalBytes) = (transfer.current, transfer.completedObjects, transfer.totalObjects, transfer.bytes, transfer.totalBytes)
    }

    var progress: AgentProgress {
        switch phase {
        case .readingFile: .readingFile
        case .waitingForUnlock: .waitingForUnlock
        case .waitingForApproval: .waitingForApproval
        case .estimating: .estimating
        case .connecting: .connecting
        case .running: .running
        case .transferring:
            .transferring(DumpProgress(current: current, completedObjects: completedObjects ?? 0, totalObjects: totalObjects, bytes: bytes ?? 0, totalBytes: totalBytes))
        }
    }
}

enum WireCoding {
    static func encode(_ message: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(message)
    }

    /// Any failure becomes an `AgentError`: the details of a decoding error could repeat parts of the message.
    static func decode<Message: Decodable>(_ type: Message.Type, from data: Data) throws(AgentError) -> Message {
        do { return try JSONDecoder().decode(type, from: data) } catch let error as AgentError { throw error } catch {
            throw AgentError(.malformedRequest, "The message is not valid.")
        }
    }
}
