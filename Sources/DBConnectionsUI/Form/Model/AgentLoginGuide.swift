import DBCore
import Foundation

/// How to make a login that can only read, in the words or the commands of each service (SVC-5). The user runs them: the app never does.
struct AgentLoginGuide: Equatable {
    struct Page: Equatable {
        var title: String
        var url: URL
    }

    var text: String
    var command: String?
    var link: Page?

    /// `nil` for the services without users.
    init?(for fields: ConnectionFields) {
        let server = fields.server, host = trimmed(server.host).lowercased()
        switch server.kind {
        case .sqlite, .memcached: return nil
        case .postgres, .mysql:
            if server.kind == .mysql, host.hasSuffix(".psdb.cloud") {
                text = "PlanetScale for MySQL does not say whether a transaction is read-only. So agents that only read cannot run anything here, with this login or with another one."
            } else if fields.agentLogin.usesIAM(for: server.kind) {
                text = "Create a database user for IAM, and give it only permission to read."
            } else {
                text = "Run this as an administrator, with a new password. The user can read every table."
                command = server.kind == .postgres ? Self.postgres : Self.mysql(database: trimmed(server.database))
            }
        case .d1:
            text = "In Cloudflare, create a custom token with only the permission Account, D1, Read. It can read every D1 database of the account."
            link = Page("API tokens of Cloudflare", "https://dash.cloudflare.com/profile/api-tokens")
        case .turso:
            text = "Run this with the CLI of Turso."
            command = "turso db tokens create <database> --read-only"
        case .bigquery:
            text = "In Google Cloud, create a service account with only the roles BigQuery Job User and BigQuery Data Viewer, which can read and not change. Use its key, or act as it."
            link = Page("Service accounts of Google Cloud", "https://console.cloud.google.com/iam-admin/serviceaccounts")
        case .redis:
            text = "Run this as an administrator, with a new password. The user can read every key."
            command = "ACL SETUSER agent_reader on ><password> ~* +@read +@connection +info"
        case .mongodb where host.hasSuffix(".mongodb.net"):
            text = "In Atlas, open Database Access and add a user with the role “Only read any database”."
            link = Page("Atlas", "https://cloud.mongodb.com")
        case .mongodb:
            text = "Run this in mongosh as an administrator. It asks for the new password. The user can read every database."
            command = Self.mongo(database: Self.authenticationDatabase(of: server))
        }
    }

    private static let postgres = "CREATE USER agent_reader PASSWORD '<password>';\nGRANT pg_read_all_data TO agent_reader;"

    private static func mysql(database: String) -> String {
        "CREATE USER 'agent_reader'@'%' IDENTIFIED BY '<password>';\nGRANT SELECT, SHOW VIEW ON `\(plain(database))`.* TO 'agent_reader'@'%';"
    }

    /// The role is always of `admin`, wherever the user is.
    private static func mongo(database: String) -> String {
        "db.getSiblingDB(\"\(plain(database))\").createUser({ user: \"agent_reader\", pwd: passwordPrompt(), roles: [{ role: \"readAnyDatabase\", db: \"admin\" }] })"
    }

    /// A session of agents looks its user up there, which is not always where the one of the user is.
    private static func authenticationDatabase(of server: ServerFields) -> String {
        ConnectionConfig(name: "", engine: .mongodb, hosts: [HostPort(host: "", port: 0)], database: server.database, options: server.options, agentCredentials: AgentCredentials())
            .forSession(.agent(readOnly: true)).authenticationDatabase
    }

    /// The name of a database goes in only if it is a plain one, so that nothing in it can end the command and start another.
    private static func plain(_ database: String) -> String {
        let isPlain = !database.isEmpty && database.utf8.count <= 64
            && database.utf8.allSatisfy { ($0 | 0x20) >= 97 && ($0 | 0x20) <= 122 || (48...57).contains($0) || $0 == 95 || $0 == 45 }
        return isPlain ? database : "<database>"
    }
}

extension AgentLoginGuide.Page {
    fileprivate init?(_ title: String, _ address: String) {
        guard let url = URL(string: address) else { return nil }
        self.init(title: title, url: url)
    }
}
