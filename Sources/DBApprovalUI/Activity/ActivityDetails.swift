import DBAgent
import DBCore
import DBPolicy
import DBStore
import Foundation

/// What `HistoryEntry` has no field for. The store cannot redact it, so it never has the statement, nor text that quotes it.
struct ActivityDetails: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case query, schema, dump, restore }

    /// A dump or a restore: what was approved, and what was left out of it (DMP-4, DMP-12).
    struct Transfer: Codable, Hashable, Sendable {
        /// `nil` when the request ended before it was known, as everything that follows.
        var format: DumpFormat?
        /// Only for dumps.
        var content: DumpContent?
        /// Only for restores.
        var options: RestoreOptions?
        /// The file of a restore drops or changes things by itself.
        var isDestructive: Bool?
        /// It has rows for tables that it does not create.
        var addsRows: Bool?
        /// The version of the server that wrote the file of a restore.
        var source: String?
        /// Of the bytes that were restored.
        var sha256: String?
        /// How many were copied or restored, once it ended.
        var objects: Int?
        /// Already redacted.
        var warnings: [String] = []
    }

    var kind: Kind
    var peer: PeerIdentity
    /// Written by the requester, already redacted.
    var reason: String?
    /// The same.
    var comments: String?
    var denial: DenialReason?
    /// The user approved it, however it ended. `nil` in entries of versions that did not keep it.
    var wasApproved: Bool?
    /// The user was not asked. `nil` is no.
    var wasAllowed: Bool?
    /// Because of an approval for a while, and not of the CLI mode of the connection (APR-9). `nil` is no.
    var wasApprovedBefore: Bool?
    /// `nil` for once, and in entries of versions that knew nothing else.
    var approvedFor: ApprovalDuration?
    /// Only with `approvedFor`.
    var approvedUpTo: AgentAction?
    /// It could run, and the user stopped it before its end.
    var wasStopped: Bool?
    var transfer: Transfer?
    /// What it read, and what it was going to read (BQ-2, D1-4).
    var usage: AuditRecord.Usage?
    /// What `ServiceKind` calls it. The entry only has the engine, and D1 and Turso have the one of a file.
    var service: String?
    var transaction: TransactionUse?

    init(kind: Kind, peer: PeerIdentity, reason: String? = nil, denial: DenialReason? = nil, wasApproved: Bool? = nil) {
        self.kind = kind
        self.peer = peer
        self.reason = reason
        self.denial = denial
        self.wasApproved = wasApproved
    }

    /// Fields that another version wrote in another way are left out instead of losing the rest.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? container.decode(Kind.self, forKey: .kind)) ?? .query
        peer = try container.decode(PeerIdentity.self, forKey: .peer)
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        comments = try? container.decodeIfPresent(String.self, forKey: .comments)
        denial = try? container.decodeIfPresent(DenialReason.self, forKey: .denial)
        wasApproved = try? container.decodeIfPresent(Bool.self, forKey: .wasApproved)
        wasAllowed = try? container.decodeIfPresent(Bool.self, forKey: .wasAllowed)
        wasApprovedBefore = try? container.decodeIfPresent(Bool.self, forKey: .wasApprovedBefore)
        approvedFor = try? container.decodeIfPresent(ApprovalDuration.self, forKey: .approvedFor)
        approvedUpTo = try? container.decodeIfPresent(AgentAction.self, forKey: .approvedUpTo)
        wasStopped = try? container.decodeIfPresent(Bool.self, forKey: .wasStopped)
        transfer = try? container.decodeIfPresent(Transfer.self, forKey: .transfer)
        usage = try? container.decodeIfPresent(AuditRecord.Usage.self, forKey: .usage)
        service = try? container.decodeIfPresent(String.self, forKey: .service)
        transaction = try? container.decodeIfPresent(TransactionUse.self, forKey: .transaction)
    }
}
