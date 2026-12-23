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
            case .access: "give agents \(connection.agentAccess.displayName.lowercased()) access"
            case .byteLimit: "let each query read up to \(ByteText.size(connection.maximumBytesPerQuery))"
            case .login: connection.agentCredentials == nil ? "let agents log in as you do" : "change the login of agents"
            }
        }
        return "\(actions.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) \(parts == [.access] ? "to" : "in") \(name)"
    }
}

extension AgentAlarm {
    /// Why agent access is paused, and what to do about it. For the settings and for an alert.
    public var explanation: String {
        switch kind {
        case .readChangedDatabase:
            "A statement that should only read changed “\(connectionName)”, and the change is saved. Agent access has been paused since \(date.formatted(date: .abbreviated, time: .shortened)). Check the database, and give agents a token that can only read before you turn it on again."
        }
    }
}
