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
            case .login: connection.agentCredentials == nil ? "let agents log in as you do" : "change the login of agents"
            }
        }
        return "\(actions.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) in \(name)"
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
