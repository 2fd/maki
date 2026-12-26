import DBAgent
import DBCore
import DBDesign
import DBStore
import Foundation

/// One request in the activity log, in words for the user.
struct ActivityItem: Identifiable, Hashable, Sendable {
    let entry: HistoryEntry
    private let details: ActivityDetails?

    init(_ entry: HistoryEntry) {
        self.entry = entry
        details = entry.details.flatMap { try? JSONDecoder().decode(ActivityDetails.self, from: $0) }
    }

    var id: HistoryEntry.ID { entry.id }
    var requester: Requester? { details.map { Requester($0.peer) } }
    var reason: String? { details?.reason }
    var comments: String? { details?.comments }
    var isSchemaRequest: Bool { kind == .schema }
    var transfer: ActivityDetails.Transfer? { details?.transfer }
    /// Entries of older versions only have the engine.
    var service: ServiceKind? { details?.service.flatMap(ServiceKind.init) ?? entry.engine?.serviceKind }
    /// As in `ServiceKind`: `Cloudflare D1`, where the engine is only SQLite.
    var serviceName: String? { service?.displayName }
    /// What a statement read and what it was going to cost, where the service charges for it.
    var usageFacts: [(label: String, value: String)] {
        guard let usage = details?.usage else { return [] }
        return (usage.estimate.map { CostContent($0).facts } ?? []) + [
            usage.rowsRead.map { ("Rows read", $0.formatted()) },
            usage.bytesRead.map { ("Data read", ByteText.size($0)) },
            // Less than what the service charges at least, or an answer that it already had. Without a word, it would be what was read.
            usage.bytesBilled.map { $0 == usage.bytesRead ? nil : ("Charged as", ByteText.size($0)) } ?? usage.bytesRead.map { _ in ("Charged as", "Unknown") },
        ].compactMap(\.self)
    }
    var transaction: TransactionContent? { details?.transaction.map(TransactionContent.init) }
    /// What a dump or a restore left out.
    var warnings: [String] { transfer?.warnings ?? [] }
    /// The others say what was asked in words of the app.
    var isStatement: Bool { kind == .query }

    /// Entries of versions without other kinds in the store only say it in the details.
    var kind: ActivityDetails.Kind {
        switch entry.kind {
        case .dump: .dump
        case .restore: .restore
        case .schemaRequest: .schema
        case .statement: details?.kind == .schema ? .schema : .query
        }
    }

    /// The start of the statement in one line, for the table.
    var summary: String {
        let start = entry.statement.prefix(400)
        return HiddenCharacters.reveal(start.split(whereSeparator: \.isWhitespace).prefix(60).joined(separator: " ")).text
    }

    struct Outcome: Hashable, Sendable {
        let title: String
        let tone: Tone
        let symbol: String

        init(_ title: String, _ tone: Tone, symbol: String? = nil) {
            self.title = title
            self.tone = tone
            self.symbol = symbol ?? tone.symbol
        }
    }

    var outcome: Outcome {
        switch entry.status {
        // Never as good as one that has everything (DMP-4).
        case .succeeded where !warnings.isEmpty: Outcome(successTitle, .warning)
        case .succeeded: Outcome(successTitle, .success)
        case .failed: Outcome("Failed", .danger)
        case .cancelled where wasStopped: Outcome("Stopped", .warning, symbol: "stop.circle")
        case .cancelled: Outcome("Withdrawn", .neutral)
        case .denied where wasApproved: Outcome("Not run", .warning, symbol: "stop.circle")
        case .denied where details?.denial == .expired: Outcome("Expired", .warning, symbol: "clock")
        case .denied: Outcome("Denied", .warning, symbol: "hand.raised")
        case .blocked: Outcome("Blocked", .warning, symbol: "lock")
        case .outcomeUnknown: Outcome("Unknown", .danger, symbol: "questionmark.circle")
        case .running: Outcome("Running", .info, symbol: "play.circle")
        }
    }

    private var successTitle: String {
        switch kind {
        case .query, .schema: "Ran"
        case .dump: "Dumped"
        case .restore: "Restored"
        }
    }

    /// It could run, however it ended. Older entries only say how they ended.
    private var wasApproved: Bool { wasAllowed || (details?.wasApproved ?? [.succeeded, .failed, .outcomeUnknown, .running].contains(entry.status)) }
    private var wasAllowed: Bool { details?.wasAllowed == true }
    /// Who decided that it could run. It starts a sentence.
    private var approval: String {
        if details?.wasApprovedBefore == true { return "An earlier approval allowed it" }
        if wasAllowed { return "It was allowed without asking you" }
        guard let duration = details?.approvedFor, let level = details?.approvedUpTo, duration != .once else { return "You approved it" }
        return "You approved it (and other \(level.nouns) \(duration == .untilQuit ? "until the requester quits" : duration.displayName.lowercased()))"
    }

    private var wasStopped: Bool { details?.wasStopped == true }

    /// One sentence about how it ended.
    var explanation: String {
        switch entry.status {
        case .succeeded where !warnings.isEmpty: "\(approval) and it ran, with \(warnings.count == 1 ? "1 warning" : "\(warnings.count.formatted()) warnings")."
        case .succeeded: "\(approval) and it ran."
        case .failed where !wasApproved: "It failed before you were asked. It didn’t run."
        case .failed where kind == .restore: "\(approval), but it failed." + (service?.failedRestore.map { " \($0)" } ?? "")
        case .failed: "\(approval), but it failed."
        case .cancelled where wasStopped && kind == .restore:
            "\(approval), and then you stopped it." + (service.map { " \($0.stoppedRestore)" } ?? "")
        case .cancelled where wasStopped: "\(approval), and then you stopped it. Nothing was saved."
        case .cancelled where wasApproved: "\(approval), but the requester left before it ran."
        case .cancelled: "The requester left before you answered."
        case .blocked where kind == .dump || kind == .restore: "\(AppIdentity.appName) refused it without asking you. It didn’t run."
        case .blocked: "The rules of the connection don’t allow it. It didn’t run, and you weren’t asked."
        case .outcomeUnknown where kind == .restore: "\(approval), and nobody knows how it ended. All of it or a part may be in the database."
        case .outcomeUnknown where kind == .dump: "\(approval), and nobody knows how it ended. The file may not be complete."
        case .outcomeUnknown: "\(approval), and nobody knows how it ended. It may have run."
        case .running: "\(approval), and it hasn’t finished."
        case .denied where wasApproved: "\(approval), but \(Self.obstacle(details?.denial)) before it ran."
        case .denied: "\(details?.denial.map(Self.explanation) ?? "It was denied.") It didn’t run."
        }
    }

    /// What stopped a request that was already approved.
    private static func obstacle(_ reason: DenialReason?) -> String {
        switch reason {
        case .connectionChanged: "the connection changed"
        case .agentAccessPaused: "the CLI mode was paused"
        case .appLocked: "\(AppIdentity.appName) was locked"
        case .termsChanged: "what you were told about it changed"
        default: "it was stopped"
        }
    }

    private static func explanation(_ reason: DenialReason) -> String {
        switch reason {
        case .deniedByUser: "You denied it."
        case .expired: "Nobody answered in time."
        case .requesterDisconnected: "The requester left before you answered."
        case .queueFull: "Too many requests were waiting."
        case .connectionChanged: "The connection changed while it waited."
        case .authenticationUnavailable: "Touch ID wasn’t available, and the macOS password isn’t allowed."
        case .agentAccessPaused: "The CLI mode was paused."
        case .appLocked: "\(AppIdentity.appName) was locked."
        case .approvalMismatch: "The approval was for another request."
        case .termsChanged: "What you were told about it changed."
        }
    }

    var duration: String? {
        entry.duration.flatMap { $0.isFinite && $0 >= 0 ? Duration.seconds(min($0, 86_400)) : nil }
            .map { $0 < .seconds(1) ? $0.formatted(.units(allowed: [.milliseconds], width: .narrow)) : $0.formatted(.units(allowed: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1))) }
    }
}
