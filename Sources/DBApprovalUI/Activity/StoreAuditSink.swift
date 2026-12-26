import DBAgent
import DBCore
import DBStore
import Foundation
import os

/// Keeps the log of agent requests in the history of the app (SEC-3). Secrets are removed before anything is written (CON-9).
public actor StoreAuditSink: AuditSink {
    private static let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "activity")

    private let history: HistoryStore
    private let connections: any ConnectionDirectory
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// - Parameter connections: tells the engine of each connection, which the rules for secrets depend on.
    public init(history: HistoryStore, connections: any ConnectionDirectory) {
        self.history = history
        self.connections = connections
    }

    public func record(_ record: AuditRecord) async {
        // Without a connection there is no engine to look up, and the vault may not be readable: each try could open a dialog of the
        // Keychain, for as many requests as a process wants to send (BLD-5).
        let connection: ConnectionConfig? = if let id = record.connectionID { try? await connections.allConnections().first { $0.id == id } } else { nil }
        do {
            try await history.record(Self.entry(for: record, on: connection))
            for observer in observers.values { observer.yield() }
        } catch {
            // Without the statement and without the message of the error, which could quote it.
            Self.logger.fault("An agent request could not be written to the activity log (\(String(describing: type(of: error)), privacy: .public))")
        }
    }

    /// An element after each new entry.
    func updates() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        observers[id] = continuation
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    /// The warnings of a service can quote the statement, which the store redacts and this does not. And the project that pays is of the connection, which
    /// leaves nothing on the disk (D7).
    private static func forTheDisk(_ usage: AuditRecord.Usage) -> AuditRecord.Usage {
        var usage = usage
        usage.estimate?.warnings = []
        usage.estimate?.billingProject = nil
        return usage
    }

    /// `HistoryStore` redacts the statement and the error message together. The reason goes in the details, so it is done here.
    static func entry(for record: AuditRecord, on connection: ConnectionConfig?) -> HistoryEntry {
        var details = ActivityDetails(kind: .query, peer: record.peer)
        details.usage = record.usage.map(Self.forTheDisk)
        details.service = connection?.serviceKind.rawValue
        details.transaction = record.transaction
        // The requester writes this name.
        let database = record.database.map { StatementRedactor.redact($0, engine: nil).statement }
        let place = database.map { connection?.engine.databaseTitle($0) ?? $0 }
        details.reason = record.reason.map { StatementRedactor.redact($0, engine: nil).statement }
        details.comments = record.comments.map { StatementRedactor.redact($0, engine: nil).statement }
        let kind: HistoryKind, statement: String
        let file: HistoryFile?
        switch record.operation {
        case .query(let text): (kind, statement, file) = (.statement, text, nil)
        case .schema(let object):
            details.kind = .schema
            (kind, statement, file) = (.schemaRequest, object.map { "Schema of \($0)" } ?? "Schema", nil)
        case .dump(let request, let path):
            let transfer = TransferRecord(dump: request, of: place, path: path, transfer: record.transfer)
            (details.kind, details.transfer) = (.dump, transfer.details)
            (kind, statement, file) = (.dump, transfer.summary, transfer.file)
        case .restore(let source, let options):
            let transfer = TransferRecord(restore: source, into: place, options: options, transfer: record.transfer)
            (details.kind, details.transfer) = (.restore, transfer.details)
            (kind, statement, file) = (.restore, transfer.summary, transfer.file)
        }
        // The user can only answer by approving or denying, and an approval for something else is not one for this.
        details.wasApproved = record.wasAnswered && ![.denied(.deniedByUser), .denied(.approvalMismatch)].contains(record.outcome)
        if record.wasAllowed { details.wasAllowed = true }
        if record.wasApprovedBefore { details.wasApprovedBefore = true }
        if record.approvedFor != .once { (details.approvedFor, details.approvedUpTo) = (record.approvedFor, record.approvedUpTo) }
        var status: HistoryStatus, rows: Int?, message: String?
        switch record.outcome {
        case .succeeded(let count): (status, rows, message) = (.succeeded, count, nil)
        case .failed(let text): (status, rows, message) = (.failed, nil, text)
        case .running: (status, rows, message) = (.running, nil, nil)
        case .outcomeUnknown(let text): (status, rows, message) = (.outcomeUnknown, nil, text)
        case .blocked(let reasons): (status, rows, message) = (.blocked, nil, reasons.joined(separator: "\n"))
        case .denied(let reason):
            details.denial = reason
            (status, rows, message) = (reason == .requesterDisconnected ? .cancelled : .denied, nil, nil)
        }
        if let stop = record.stop {
            // The outcome says that it failed or that nobody knows, and the message only that it was cancelled.
            (status, message) = (.cancelled, nil)
            details.wasStopped = true
            details.transfer?.warnings = TransferRecord.redacted(stop.notes)
        }
        return HistoryEntry(id: record.id, date: record.date, connectionID: record.connectionID, connectionName: record.connectionName,
                            engine: connection?.engine, database: database, origin: .agent, kind: kind, statement: statement, status: status, duration: record.duration, rowCount: rows,
                            errorMessage: message, details: try? JSONEncoder().encode(details), wasAnswered: record.wasAnswered, file: file)
    }
}
