import DBCore

/// What a client asks for. Each connection to the socket carries one request.
public enum AgentRequest: Sendable, Hashable {
    /// Never shows anything to the user, even while the app is locked (LOCK-5).
    case status
    case connections
    case run(AgentJob)
}

/// An operation on one connection. Everything here comes from the requester.
public struct AgentJob: Sendable, Hashable {
    /// What is asked for. The app completes it to make the `AgentOperation` that the user approves.
    public enum Operation: Sendable, Hashable {
        case query(statement: String)
        /// `object == nil` lists objects; otherwise describes one.
        case schema(object: String?)
        /// Writes to the file that comes with the request. Without a format, the usual one of the engine. `objects` are names as in
        /// `schema`, and `nil` is the whole database.
        case dump(format: DumpFormat? = nil, objects: [String]? = nil, content: DumpContent = .structureAndData)
        /// Reads the file that comes with the request.
        case restore(RestoreOptions)
    }

    public static let defaultRowLimit = 1_000
    public static let defaultTimeout = Duration.seconds(60)
    /// Longer timeouts are cut to this. The drivers give up at the same time.
    public static let maximumTimeout = Duration.seconds(600)
    /// The same for dumps and restores, which have no limit of their own.
    public static let maximumTransferTimeout = Duration.seconds(7 * 86_400)

    /// Alias or name.
    public var connection: String
    public var operation: Operation
    /// `nil` uses the database of the connection.
    public var database: String?
    public var reason: String?
    public var rowLimit: Int
    /// For the statement alone, without the wait for the user. `nil` is `defaultTimeout` for a statement, and no limit for a dump or a
    /// restore.
    public var timeout: Duration?
    /// `false` for `--no-transaction` (TX-2). Only for a query.
    public var usesTransaction: Bool

    public init(connection: String, operation: Operation, database: String? = nil, reason: String? = nil,
                rowLimit: Int = AgentJob.defaultRowLimit, timeout: Duration? = nil, usesTransaction: Bool = true) {
        self.connection = connection
        self.operation = operation
        self.database = database
        self.reason = reason
        self.rowLimit = rowLimit
        self.timeout = timeout
        self.usesTransaction = usesTransaction
    }
}

extension AgentJob.Operation {
    /// `nil` when no file may come with the request.
    var fileUse: RequestFile.Use? {
        switch self {
        case .query, .schema: nil
        case .dump: .toWrite
        case .restore: .toRead
        }
    }

    /// Continues “the”.
    var noun: String {
        switch self {
        case .query, .schema: "statement"
        case .dump: "dump"
        case .restore: "restore"
        }
    }

    /// Then not knowing how it ended matters.
    var canChangeData: Bool { if case .dump = self { false } else { true } }
}

/// What is happening with a request before its reply.
public enum AgentProgress: Sendable, Hashable {
    /// The app copies and inspects the file of a restore, to show the user what it has.
    case readingFile
    case waitingForUnlock, waitingForApproval
    /// The app asks a service what the statement reads and costs: before the user is asked, and again once it is approved (BQ-2). Nothing has
    /// run yet.
    case estimating
    /// Approved. Nothing has run yet.
    case connecting
    /// From here on the statement may have an effect, even if no reply arrives.
    case running
    /// A dump or a restore that runs. It arrives now and then, also when nothing changed.
    case transferring(DumpProgress)
}

public enum AgentReply: Sendable, Hashable {
    case status(AgentStatus)
    case connections([AgentConnection])
    case result(AgentResult)
    case transfer(AgentTransfer)
}

public struct AgentStatus: Sendable, Hashable, Codable {
    public var version: String
    public var isLocked: Bool
    public var isPaused: Bool
    /// Requests that wait for the user, including the one on screen.
    public var pendingRequests: Int
    public init(version: String, isLocked: Bool, isPaused: Bool, pendingRequests: Int) {
        self.version = version
        self.isLocked = isLocked
        self.isPaused = isPaused
        self.pendingRequests = pendingRequests
    }
}

/// All that an agent can know about a connection before a query is approved (CLI-1).
public struct AgentConnection: Sendable, Hashable, Codable {
    public var alias: String
    public var name: String
    /// The language of its statements.
    public var engine: Engine
    /// How it is reached: Cloudflare D1 and Turso are SQLite too, and have limits and costs of their own.
    public var service: ServiceKind
    public var environment: ConnectionEnvironment
    public var access: AgentAccess
    /// - Parameter service: `nil` for the one that every connection of `engine` has.
    public init(alias: String, name: String, engine: Engine, service: ServiceKind? = nil, environment: ConnectionEnvironment, access: AgentAccess) {
        self.alias = alias
        self.name = name
        self.engine = engine
        self.service = service ?? engine.serviceKind
        self.environment = environment
        self.access = access
    }

    private enum CodingKeys: String, CodingKey { case alias, name, engine, service, environment, access }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let service = try container.decode(String.self, forKey: .service)
        guard let kind = ServiceKind(rawValue: service) else { throw DecodingError.dataCorruptedError(forKey: .service, in: container, debugDescription: "unknown service") }
        self.init(alias: try container.decode(String.self, forKey: .alias), name: try container.decode(String.self, forKey: .name), engine: try container.decode(Engine.self, forKey: .engine),
                  service: kind, environment: try container.decode(ConnectionEnvironment.self, forKey: .environment), access: try container.decode(AgentAccess.self, forKey: .access))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(alias, forKey: .alias)
        try container.encode(name, forKey: .name)
        try container.encode(engine, forKey: .engine)
        try container.encode(service.rawValue, forKey: .service)
        try container.encode(environment, forKey: .environment)
        try container.encode(access, forKey: .access)
    }
}

public struct AgentResult: Sendable, Hashable {
    /// One for each statement. Describing an object gives its columns, indexes and foreign keys, named in `commandTag`.
    public var results: [ResultSet]
    /// What the reader must know about the data, such as rows left out (SEC-4). Each one is a sentence.
    public var notes: [String]
    public init(results: [ResultSet], notes: [String] = []) { self.results = results; self.notes = notes }
}
