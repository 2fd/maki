import DBAgent
import DBCore
import DBStore
import Foundation

// What the user reads about the rules for agents outside of the settings.

extension AgentAccessIncrease {
    /// Completes “Maki is trying to …”, for everything that the change does at once.
    var authenticationReason: String {
        let name = "“\(connection.name)”"
        let actions = Part.allCases.filter(parts.contains).map { part in
            switch part {
            case .access: "change the CLI mode (\(connection.agentAccess.summary))"
            case .byteLimit: "let each query read up to \(ByteText.size(connection.maximumBytesPerQuery))"
            case .duration: "suggest approving “\(connection.suggestedDuration.displayName)”"
            case .login: connection.agentCredentials == nil ? "let agents log in as you do" : "change the login of agents"
            }
        }
        return "\(actions.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) in \(name)"
    }
}

extension AgentAction {
    /// With the ones that it covers: `read, update and delete`.
    var verbs: String {
        switch self {
        case .read: "read"
        case .update: "read and update"
        case .delete: "read, update and delete"
        }
    }

    /// `reads, updates and deletes`
    var nouns: String {
        switch self {
        case .read: "reads"
        case .update: "reads and updates"
        case .delete: "reads, updates and deletes"
        }
    }
}

extension StandingApproval {
    var what: String { "Can \(level.verbs)" }
    var who: String { requester.isTerminal ? "A terminal (\(requester.name) \(requester.process.pid.formatted(.number.grouping(.never))))" : "\(Requester.short(requester.name)) (\(requester.process.pid.formatted(.number.grouping(.never))))" }
    var place: String { [connectionName, database?.revealedName].compactMap(\.self).joined(separator: " · ") }
    /// Rounded up, so that it never says zero.
    var end: String {
        guard let remaining else { return requester.isTerminal ? "until it closes" : "until it quits" }
        let minutes = max(1, Int((remaining / .seconds(60)).rounded(.up)))
        return "\(Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(Locale(identifier: "en_US")))) left"
    }
}

extension AgentAlarm {
    /// Why the CLI mode is paused, and what to do about it. For the settings and for an alert.
    public var explanation: String {
        switch kind {
        case .readChangedDatabase:
            "A statement that should only read changed “\(connectionName)”, and the change is saved. The CLI mode has been paused since \(date.formatted(date: .abbreviated, time: .shortened)). Check the database, and give agents a token that can only read before you turn it on again."
        }
    }
}
