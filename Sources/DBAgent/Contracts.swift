import CryptoKit
import DBCore
import DBPolicy
import Foundation

/// Process that sent a request, read from the kernel, never from the message (APR-2).
public struct PeerProcess: Sendable, Hashable, Codable {
    public var pid: Int32
    public var name: String
    public var path: String?
    public init(pid: Int32, name: String, path: String? = nil) { self.pid = pid; self.name = name; self.path = path }
}

/// The program that an approval for a while is for (APR-9): the agent, or the shell of the terminal where the user typed the command. It is the
/// closest process that does not end with each command.
public struct PeerAnchor: Sendable, Hashable {
    /// What tells it apart. The name does not: a process can call itself anything.
    public struct Process: Sendable, Hashable {
        public var pid: Int32
        /// Microseconds since 1970. The system uses the numbers of the processes again.
        public var startedAt: UInt64
        /// A process can go on as another program.
        public var path: String?
        public init(pid: Int32, startedAt: UInt64, path: String? = nil) { self.pid = pid; self.startedAt = startedAt; self.path = path }
    }

    public var process: Process
    public var name: String
    public var isTerminal: Bool
    public init(process: Process, name: String, isTerminal: Bool = false) { self.process = process; self.name = name; self.isTerminal = isTerminal }
}

public struct PeerIdentity: Sendable, Hashable, Codable {
    /// From the CLI itself up to the outermost app, e.g. `makisql`, `zsh`, `claude`, `Terminal`.
    public var chain: [PeerProcess]
    public var workingDirectory: String?
    /// `nil` when no process lasts longer than the request, or nobody can tell. Not in the log, where it says nothing.
    public var anchor: PeerAnchor?
    public init(chain: [PeerProcess], workingDirectory: String? = nil, anchor: PeerAnchor? = nil) {
        self.chain = chain
        self.workingDirectory = workingDirectory
        self.anchor = anchor
    }

    private enum CodingKeys: String, CodingKey { case chain, workingDirectory }
}

public enum AgentOperation: Sendable, Hashable, Codable {
    case query(statement: String)
    /// `object == nil` lists objects; otherwise describes one.
    case schema(object: String?)
    /// The requester opened the file at `path`, and will read what is written there (D11, DMP-13). The kernel gives the path, and with
    /// `makisql` it ends in `.partial`, which is taken away when the dump is complete. `request` is `nil` only in the log, when the request
    /// ended before the app knew the engine.
    case dump(DumpRequest?, path: String)
    case restore(RestoreSource, options: RestoreOptions)

    public var isDump: Bool { if case .dump = self { true } else { false } }
}

/// The file of a restore. What runs is a private copy of it (DMP-6): `path` only tells the user where it came from.
public struct RestoreSource: Sendable, Hashable, Codable {
    public struct Contents: Sendable, Hashable, Codable {
        /// In hexadecimal. The approval is for these bytes.
        public var sha256: String
        /// What the file says about itself. Long lists are cut, and then the last warning says so.
        public var inspection: DumpInspection
        public init(sha256: String, inspection: DumpInspection) { self.sha256 = sha256; self.inspection = inspection }
    }

    /// As the kernel gives it.
    public var path: String
    public var size: Int64
    /// `nil` only in the log, when the request ended before the app read the file.
    public var contents: Contents?
    public init(path: String, size: Int64, contents: Contents? = nil) { self.path = path; self.size = size; self.contents = contents }
}

/// How a dump or a restore that reached its end went (DMP-12).
public struct AgentTransfer: Sendable, Hashable, Codable {
    /// Where the file is. The dump of an agent gets its last name after the app wrote it.
    public var path: String
    public var format: DumpFormat
    public var bytes: Int64
    public var objects: Int
    /// Rows, documents or keys; `nil` when the tool does not say.
    public var items: Int?
    /// What was left out, or could not be done (DMP-4).
    public var warnings: [String]
    public init(path: String, format: DumpFormat, bytes: Int64, objects: Int, items: Int? = nil, warnings: [String] = []) {
        self.path = path
        self.format = format
        self.bytes = bytes
        self.objects = objects
        self.items = items
        self.warnings = warnings
    }
}

/// Everything the user approves. Immutable: what is shown is what runs (APR-3, APR-8).
public struct ApprovalRequest: Sendable, Identifiable {
    public let id: UUID
    public let receivedAt: Date
    public let expiresAt: Date
    public let peer: PeerIdentity
    /// Snapshot of the connection when the request arrived.
    public let connection: ConnectionConfig
    /// Database the session will use, after applying `--database`.
    public let database: String?
    public let operation: AgentOperation
    /// All of the connection, with what the user approved for a while as allowed (APR-9). What this request needs is `assessment.action`.
    public let access: AgentAccess
    public let assessment: StatementAssessment
    /// Text written by the requester. Untrusted.
    public let reason: String?
    /// What the requester wrote in the comments of a statement that was written again without them (RO-9). Untrusted, one in each line.
    public let comments: String?
    public let rowLimit: Int
    /// What the service said that a statement reads and costs, without running it (BQ-2). `nil` when nobody can tell.
    public let estimate: QueryEstimate?
    /// Who makes sure that nothing changes (D14). `nil` when the session may write, and for a dump, which is only ever read by this app.
    public let guarantee: ReadOnlyGuarantee?
    /// `nil` when there is nothing to say about it: a schema, a dump, a restore, or a read where the service has no transactions (TX-3).
    public let transaction: TransactionUse?

    public init(id: UUID = UUID(), receivedAt: Date, expiresAt: Date, peer: PeerIdentity, connection: ConnectionConfig, database: String?,
                operation: AgentOperation, access: AgentAccess, assessment: StatementAssessment, reason: String?, rowLimit: Int,
                estimate: QueryEstimate? = nil, guarantee: ReadOnlyGuarantee? = nil, transaction: TransactionUse? = nil,
                comments: String? = nil) {
        self.id = id
        self.receivedAt = receivedAt
        self.expiresAt = expiresAt
        self.peer = peer
        self.connection = connection
        self.database = database
        self.operation = operation
        self.access = access
        self.assessment = assessment
        self.reason = reason
        self.rowLimit = rowLimit
        self.estimate = estimate
        self.guarantee = guarantee
        self.transaction = transaction
        self.comments = comments
    }

    /// The connection does not let it run without asking. Whatever was denied never gets here.
    public var needsApproval: Bool { access[assessment.action] != .allow }
    /// What the user can choose when approving it.
    public var durations: [ApprovalDuration] { StandingApprovals.Scope(self) == nil ? [.once] : ApprovalDuration.allCases }
    /// Up to where the user can approve for a while: what it needs, and more if the connection asks for that too. An approval covers what is under it.
    public var levels: [AgentAction] {
        guard StandingApprovals.Scope(self) != nil else { return [assessment.action] }
        return AgentAction.allCases.filter { $0 >= assessment.action && connection.agentAccess[$0] == .ask }
    }
    /// See `AgentAccess.needsReadOnlySession`.
    public var isReadOnlySession: Bool { access.needsReadOnlySession(for: assessment.action) }

    /// Hash of everything that decides what runs and where, and of what the user was told that it costs. Recomputed right before execution
    /// (APR-8).
    public var digest: Data {
        struct Bound: Encodable {
            let request: UUID, connection: ConnectionConfig, database: String?, operation: AgentOperation, access: AgentAccess, action: AgentAction, rowLimit: Int
            let estimate: QueryEstimate?, guarantee: ReadOnlyGuarantee?, transaction: TransactionUse?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Encoding plain Codable structs cannot fail.
        let data = try! encoder.encode(Bound(request: id, connection: connection, database: database, operation: operation,
                                             access: access, action: assessment.action, rowLimit: rowLimit, estimate: estimate, guarantee: guarantee, transaction: transaction))
        return Data(SHA256.hash(data: data))
    }
}

public enum DenialReason: String, Sendable, Hashable, Codable {
    case deniedByUser, expired, requesterDisconnected, queueFull, connectionChanged, authenticationUnavailable, agentAccessPaused, appLocked
    /// The approval belongs to another request.
    case approvalMismatch
    /// The user approved it, and by then it cost more, or the server did not refuse changes any more.
    case termsChanged
}

public enum ApprovalDecision: Sendable, Hashable {
    /// `digest` must equal the digest of the request that is about to run. The others have to be of its `durations` and `levels`. Without a level, it
    /// is what the request needs. Once is only for the request, so then there is no other.
    case approved(digest: Data, duration: ApprovalDuration = .once, upTo: AgentAction? = nil)
    case denied(DenialReason)
}

/// Shows the request and authenticates the user. The app implements it with the approval panel; tests with a stub.
/// Must return `.denied(.requesterDisconnected)` promptly when the calling task is cancelled, and close its UI.
public protocol ApprovalAuthority: Sendable {
    func requestApproval(for request: ApprovalRequest) async -> ApprovalDecision
    /// The CLI mode of the connection allows it, or an earlier approval does, so nobody approves it now (D2, APR-9). Its record in the `AuditSink` says when it ends.
    func willRunWithoutAsking(_ request: ApprovalRequest) async
}

extension ApprovalAuthority {
    public func willRunWithoutAsking(_ request: ApprovalRequest) async {}
}

/// The whole-app lock as the broker sees it (LOCK-5). The app implements it; tests use a stub.
public protocol AppLockGate: Sendable {
    /// Current state, without showing anything. Checked again right before a statement runs.
    func isLocked() async -> Bool
    /// Returns `nil` at once when unlocked. Otherwise asks the user to unlock, naming only the requesting process, and
    /// returns `nil` after a successful unlock or the reason why not. Same cancellation rules as `ApprovalAuthority`.
    func requestUnlock(for peer: PeerIdentity, expiresAt: Date) async -> DenialReason?
}

/// Live view of the user's connections. Always asks the store: configs may change while a request waits.
public protocol ConnectionDirectory: Sendable {
    func allConnections() async throws -> [ConnectionConfig]
}

/// How the user says yes to a request (APR-5).
public enum ApprovalMethod: String, Sendable, Hashable, Codable, CaseIterable {
    case touchID
    /// A click, which does not prove who makes it.
    case button
}

public struct AgentPolicy: Sendable, Hashable, Codable {
    public var isPaused: Bool
    public var approvalTimeout: TimeInterval
    public var maximumRows: Int
    public var maximumResponseBytes: Int
    public var maximumQueueLength: Int
    /// With Touch ID, a Mac that does not have it at the moment uses the button (APR-5).
    public var approvalMethod: ApprovalMethod
    /// What the approval window has chosen for the connections that do not say it (APR-9).
    public var suggestedDuration: ApprovalDuration
    public init(isPaused: Bool = false, approvalTimeout: TimeInterval = 120, maximumRows: Int = 10_000,
                maximumResponseBytes: Int = 3_500_000, maximumQueueLength: Int = 20, approvalMethod: ApprovalMethod = .touchID, suggestedDuration: ApprovalDuration = .once) {
        self.isPaused = isPaused
        self.approvalTimeout = approvalTimeout
        self.maximumRows = maximumRows
        self.maximumResponseBytes = maximumResponseBytes
        self.maximumQueueLength = maximumQueueLength
        self.approvalMethod = approvalMethod
        self.suggestedDuration = suggestedDuration
    }
}

public protocol AgentPolicyProviding: Sendable {
    func currentPolicy() async -> AgentPolicy
    /// Nothing of agents runs from now on, until the user turns the access on again. It works also when the policy cannot be saved.
    func pause(because alarm: AgentAlarm) async
}

/// Something that this app is there to prevent, and that happened anyway.
public struct AgentAlarm: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        /// A statement that should only read changed the database. Cloudflare D1 only says it when it is done (D1-2).
        case readChangedDatabase
    }
    public var kind: Kind
    public var date: Date
    public var connectionName: String
    /// Of its `ApprovalRequest` and its `AuditRecord`.
    public var requestID: UUID
    public init(_ kind: Kind, date: Date = Date(), connectionName: String, requestID: UUID) {
        self.kind = kind
        self.date = date
        self.connectionName = connectionName
        self.requestID = requestID
    }
}

public enum AuditOutcome: Sendable, Hashable, Codable {
    /// `rows` is `nil` when nobody counted them, as in some dumps.
    case succeeded(rows: Int?)
    case failed(message: String)
    case denied(DenialReason)
    /// Rejected before asking the user (D4).
    case blocked(reasons: [String])
    /// Approved, and not finished yet. If the app ends before the next record of the request, it may have run.
    case running
    /// It was sent, and nobody knows whether it ran.
    case outcomeUnknown(message: String)
}

/// One line of the activity log. Never contains returned data (SEC-3).
public struct AuditRecord: Sendable, Hashable, Codable, Identifiable {
    /// The user stopped what had been approved, with `AgentBroker.cancel`.
    public struct Stop: Sendable, Hashable, Codable {
        /// What it had done until then, if the server said it.
        public var notes: [String]
        public init(notes: [String] = []) { self.notes = notes }
    }

    /// What the statement reads, where the service charges for it.
    public struct Usage: Sendable, Hashable, Codable {
        /// Before it ran. Also of a statement that was refused for it.
        public var estimate: QueryEstimate?
        /// After it ran.
        public var rowsRead: Int?
        public var bytesRead: Int64?
        /// What the service charges for, which can be more than what it read.
        public var bytesBilled: Int64?
        public init(estimate: QueryEstimate? = nil, rowsRead: Int? = nil, bytesRead: Int64? = nil, bytesBilled: Int64? = nil) {
            self.estimate = estimate
            self.rowsRead = rowsRead
            self.bytesRead = bytesRead
            self.bytesBilled = bytesBilled
        }
    }

    public var id: UUID
    public var date: Date
    public var peer: PeerIdentity
    public var connectionID: UUID?
    public var connectionName: String
    /// The one of `ApprovalRequest`. `nil` when the engine has none, or when the request was refused before the app knew it.
    public var database: String?
    public var operation: AgentOperation
    public var reason: String?
    public var outcome: AuditOutcome
    public var duration: TimeInterval?
    /// Whether the user approved or denied the request. Nothing limits how many requests a process can send that end in another way,
    /// so the log must not let them push out the ones that were answered.
    public var wasAnswered: Bool
    /// The user was not asked, because the CLI mode of the connection allowed it, or an earlier approval did.
    public var wasAllowed = false
    /// It was the earlier approval (APR-9).
    public var wasApprovedBefore = false
    /// What the user chose when approving this one. `nil` if they did not.
    public var approvedFor: ApprovalDuration?
    public var approvedUpTo: AgentAction?
    /// Only for a dump or a restore that succeeded.
    public var transfer: AgentTransfer?
    /// Only when it is what ended the request. `outcome` says if it may have had an effect until then.
    public var stop: Stop?
    /// `nil` where nobody measures it.
    public var usage: Usage?
    /// The one of `ApprovalRequest`.
    public var transaction: TransactionUse?
    /// The ones of `ApprovalRequest`.
    public var comments: String?
    /// - Parameter wasAnswered: `nil` decides it from the outcome.
    public init(id: UUID, date: Date, peer: PeerIdentity, connectionID: UUID?, connectionName: String, database: String? = nil, operation: AgentOperation, reason: String?,
                outcome: AuditOutcome, duration: TimeInterval?, wasAnswered: Bool? = nil, transfer: AgentTransfer? = nil, stop: Stop? = nil,
                usage: Usage? = nil, transaction: TransactionUse? = nil, comments: String? = nil) {
        self.id = id
        self.date = date
        self.peer = peer
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.database = database
        self.operation = operation
        self.reason = reason
        self.outcome = outcome
        self.duration = duration
        let isUsuallyAnswered = switch outcome {
        case .succeeded, .failed, .denied(.deniedByUser), .running, .outcomeUnknown: true
        case .denied, .blocked: false
        }
        self.wasAnswered = wasAnswered ?? isUsuallyAnswered
        self.transfer = transfer
        self.stop = stop
        self.usage = usage
        self.transaction = transaction
        self.comments = comments
    }
}

/// A request that the user approves has two records: one before it runs, and the one of its end, which takes the place of the first.
public protocol AuditSink: Sendable {
    func record(_ record: AuditRecord) async
}
