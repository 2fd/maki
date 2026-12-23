import Foundation
import Testing
@testable import DBCore

/// What the activity log says about a connection that failed (D7). The messages are the ones of the drivers, `ssh` and the servers.
struct ConnectionMaskTests {
    private static func hide(_ text: String, hosts: [String] = ["db.example.com"], srv: Bool = false, user: String? = "app", ssh: SSHConfig? = nil,
                             _ subject: ConnectionMask.Subject = .connection) -> String {
        let connection = ConnectionConfig(name: "Shop", engine: srv ? .mongodb : .postgres, hosts: hosts.map { HostPort(host: $0, port: 5432) }, usesSRV: srv, username: user, ssh: ssh)
        return ConnectionMask(connection).hide(in: text, subject)
    }

    @Test(arguments: [
        ("Nothing accepts connections at db.example.com:5432.", "Nothing accepts connections at <server>."),
        ("db.example.com:5432 did not answer.", "<server> did not answer."),
        ("The host “DB.Example.com” does not exist.", "The host “<server>” does not exist."),
        ("It is db.example.com.", "It is <server>."),
        ("The TLS handshake with db.example.com:5432 failed: bad certificate", "The TLS handshake with <server> failed: bad certificate"),
        // PostgreSQL and MySQL name the user, and this Mac as they see it.
        ("password authentication failed for user \"app\" (28P01)", "password authentication failed for user \"<user>\" (28P01)"),
        ("la autentificación password falló para el usuario «app»", "la autentificación password falló para el usuario «<user>»"),
        ("no pg_hba.conf entry for host \"192.168.1.20\", user \"app\", database \"shop\"", "no pg_hba.conf entry for host \"<server>\", user \"<user>\", database \"shop\""),
        ("Access denied for user 'app'@'10.0.0.5' (using password: YES) (1045)", "Access denied for user '<user>' (using password: YES) (1045)"),
        // Servers that only the primary knows.
        ("mongo-2.internal:27017 belongs to the replica set “rs1”, not to “rs0”.", "<server> belongs to the replica set “rs1”, not to “rs0”."),
        ("", ""),
    ])
    func hidesServersAndUsers(_ message: String, _ expected: String) {
        #expect(Self.hide(message) == expected)
    }

    /// Short names must not damage the rest of the message.
    @Test(arguments: [
        "The application does not support app-level retries, e.g. at the db-example or mydb server.", "The server version 16.2.1 is too old, use app.",
        "The server asks for a login method that this app does not support: gss.", "", "There is an error in /etc/ssl/openssl.cnf or my.cnf. Look at pg_hba.conf and /opt/app.example/log.",
        "Unable to negotiate: no matching key exchange method found. Their offer: curve25519-sha256@libssh.org,ssh-ed25519-cert-v01@openssh.com",
        "Host key verification failed. The host key is not known. The hostname is wrong.",
    ])
    func leavesOtherWordsAlone(_ message: String) { #expect(Self.hide(message) == message) }

    @Test func hidesTheTunnel() {
        let ssh = SSHConfig(host: "bastion", username: "ada")
        #expect(Self.hide("The SSH tunnel through “bastion” works, but the connection to db.example.com:5432 is closed at once. Check that “bastion” can reach it.", ssh: ssh)
            == "The SSH tunnel through “<SSH server>” works, but the connection to <server> is closed at once. Check that “<SSH server>” can reach it.")
        #expect(Self.hide("The SSH tunnel through “bastion” failed: ada@bastion: Permission denied (publickey).", ssh: ssh)
            == "The SSH tunnel through “<SSH server>” failed: <user>@<SSH server>: Permission denied (publickey).")
        // The real address behind an alias of `~/.ssh/config`.
        #expect(Self.hide("ssh: connect to host 203.0.113.7 port 22: Connection refused", ssh: ssh) == "ssh: connect to host <server>: Connection refused")
        #expect(Self.hide("ssh: connect to host jump.example.org port 2222: Connection refused", ssh: ssh) == "ssh: connect to host <server>: Connection refused")
    }

    /// With an alias of `~/.ssh/config`, the real names are only in what `ssh` writes.
    @Test(arguments: [
        ("ssh: Could not resolve hostname bastion.corp.example.com: nodename nor servname provided, or not known", "ssh: Could not resolve hostname <server>: nodename nor servname provided, or not known"),
        ("ssh: Could not resolve hostname bastion-2: nodename nor servname provided, or not known", "ssh: Could not resolve hostname <server>: nodename nor servname provided, or not known"),
        ("deploy@bastion.corp.example.com: Permission denied (publickey).", "<user>@<server>: Permission denied (publickey)."),
        ("CORP\\deploy+ci@bastion-2: Permission denied (publickey).", "<user>@<server>: Permission denied (publickey)."),
        ("deploy@[2001:db8::7]:22 is closed", "<user>@<server> is closed"),
        ("ssh: connect to host 2001:db8::7 port 22: Connection refused", "ssh: connect to host <server>: Connection refused"),
        ("fe80::1%en0 did not answer at 10:20:30.", "<server> did not answer at 10:20:30."),
        ("No ED25519 host key is known for bastion-2 and you have requested strict checking.", "No ED25519 host key is known for <server> and you have requested strict checking."),
        ("Host key for [jump.example.org]:2222 has changed and you have requested strict checking.", "Host key for [<server>]:2222 has changed and you have requested strict checking."),
        ("Timeout, server bastion-2 not responding.", "Timeout, server <server> not responding."),
        ("kex_exchange_identification: Connection closed by remote host Connection closed by 203.0.113.7 port 22", "kex_exchange_identification: Connection closed by remote host Connection closed by <server>"),
    ])
    func hidesWhatOnlySSHKnows(_ message: String, _ expected: String) {
        #expect(Self.hide("The SSH tunnel through “bastion” failed: \(message)", user: nil, ssh: SSHConfig(host: "bastion")) == "The SSH tunnel through “<SSH server>” failed: \(expected)")
    }

    @Test(arguments: ["orders-db.prod.example.com, orders-ro.prod.example.com", "*.prod.example.com, orders-db, 10.0.0.9", "Orders Database", "localhost"])
    func hidesTheNamesOfACertificate(_ names: String) {
        #expect(Self.hide("The server certificate is not valid for “db.example.com”. It is for \(names).") == "The server certificate is not valid for “<server>”. It is for <server>.")
    }

    @Test func theKindOfErrorSaysWhatItIsAbout() {
        let mask = ConnectionMask(ConnectionConfig(name: "Shop", engine: .mysql, hosts: [HostPort(host: "db", port: 3306)], username: "app"))
        let denied = DBError.server(ServerError(message: "Host 'mac.example.com' is not allowed", code: "1130"))
        #expect(mask.message(of: denied, isConnecting: true) == "Host '<server>' is not allowed (1130)")
        #expect(mask.message(of: denied) == "Host 'mac.example.com' is not allowed (1130)")
        #expect(mask.message(of: .server(ServerError(message: "SELECT command denied to user 'app'@'10.1.2.3' for table 'db'"))) == "SELECT command denied to user '<user>' for table 'db'")
        #expect(mask.message(of: .unsupported("“db.users.watch” is not supported.")) == "“db.users.watch” is not supported.")
        #expect(mask.message(of: .outcomeUnknown("Lost db:3306.")) == "Lost <server>.")
        #expect(mask.message(of: .connection(String(repeating: "a ", count: 9_000))).count == 8_000)
    }

    @Test func hidesEveryKindOfHost() {
        #expect(Self.hide("Nothing accepts connections at [fe80::1]:5432. The host “fe80::1” is down.", hosts: ["fe80::1"])
            == "Nothing accepts connections at <server>. The host “<server>” is down.")
        #expect(Self.hide("a.example.com:1 and b.example.com failed", hosts: ["a.example.com", "b.example.com"]) == "<server> and <server> failed")
        #expect(Self.hide("The host “datenbank.münchen.example” does not exist.", hosts: ["datenbank.münchen.example"]) == "The host “<server>” does not exist.")
        #expect(Self.hide("DNS has no MongoDB servers for “c0.ab1cd.mongodb.net”. c0-shard-00-01.ab1cd.mongodb.net went away.", hosts: ["c0.ab1cd.mongodb.net"], srv: true)
            == "DNS has no MongoDB servers for “<server>”. <server> went away.")
    }

    /// The names in a message about a statement are usually the ones of the statement.
    @Test(arguments: [
        ("relation \"app\" does not exist", "relation \"app\" does not exist"),
        ("User app has no permissions to run the 'set' command", "User <user> has no permissions to run the 'set' command"),
        ("DELETE command denied to user 'app'@'10.0.0.5' for table 'app'", "DELETE command denied to user '<user>' for table 'app'"),
        ("invalid input syntax for type inet: \"10.0.0.5:80\"", "invalid input syntax for type inet: \"10.0.0.5:80\""),
    ])
    func statementErrorsKeepTheirNames(_ message: String, _ expected: String) {
        #expect(Self.hide(message, .statement) == expected)
    }

    @Test func survivesHostileInput() {
        for piece in ["app@", "'app'@'", "user app ", "[", "[::1", ":1", "a:1", "db.example.com", "1.1.1.1", ".", " port ", "«app»", "\u{301}", "é", "+a", "a@", "a.b ", "it is for "] {
            for subject in [ConnectionMask.Subject.connection, .statement] {
                _ = Self.hide(String(repeating: piece, count: 8_000 / piece.unicodeScalars.count), hosts: ["::1", "db.example.com", ""], subject)
            }
        }
    }
}

/// Services have other names that must not stay on the disk (D7).
@Suite struct ServiceMaskTests {
    private func hidden(_ message: String, _ config: ConnectionConfig) -> [String] {
        [DBError.connection(message), .file(message), .server(ServerError(message: message)), .unsupported(message)].map { ConnectionMask(config).message(of: $0) }
    }

    @Test func hidesTheFileAndItsFolderInEveryMessage() {
        let config = ConnectionServiceTests.file
        #expect(Set(hidden("unable to open /Users/ada/notes.db", config)) == ["unable to open <file>"])
        #expect(Set(hidden("“/users/ADA/Notes.db-wal” is locked", config)) == ["“<file>-wal” is locked"])
        #expect(Set(hidden("The folder /Users/ada cannot be written.", config)) == ["The folder <folder> cannot be written."])
        #expect(Set(hidden("/Users/ada/other.db", config)) == ["<folder>/other.db"])
    }

    /// `users` can be a file, and it is also a table.
    @Test func theNameOfTheFileAloneIsOnlyHiddenInWhatIsAboutTheConnection() {
        let config = ConnectionConfig(name: "x", engine: .sqlite, service: .file(SQLiteFile(path: "/data/users")))
        #expect(ConnectionMask(config).message(of: .connection("users is encrypted")) == "<file> is encrypted")
        #expect(ConnectionMask(config).message(of: .server(ServerError(message: "no such table: users"))) == "no such table: users")
    }

    @Test func hidesPathsWithAccentsAndTheOnesOfTheHomeFolder() {
        let decomposed = "/datos/Peque\u{6E}\u{303}o/\u{130}.db", composed = decomposed.precomposedStringWithCanonicalMapping
        let config = ConnectionConfig(name: "x", engine: .sqlite, service: .file(SQLiteFile(path: decomposed)))
        #expect(Set(hidden("a \(composed) b \(decomposed) c", config)) == ["a <file> b <file> c"])
        let home = ConnectionConfig(name: "x", engine: .sqlite, service: .file(SQLiteFile(path: NSHomeDirectory() + "/a/b.db")))
        #expect(Set(hidden("see ~/a/b.db", home)) == ["see <file>"])
    }

    @Test func aShopEndingIsNotADomain() {
        #expect(ConnectionMask(ConnectionServiceTests.file).message(of: .connection("other.sqlite is not a database")) == "other.sqlite is not a database")
    }

    @Test func hidesAccountsDatabasesAndProjects() {
        #expect(Set(hidden("GET /accounts/acc0unt/d1/database/d4tabase failed", ConnectionServiceTests.d1)) == ["GET /accounts/<account>/d1/database/<database> failed"])
        let missing = "Not found: Table sales-prod:shop.orders"
        #expect(ConnectionMask(ConnectionServiceTests.bigQuery).message(of: .server(ServerError(message: missing))) == "Not found: Table <project>:shop.orders")
        #expect(hidden(missing, ConnectionServiceTests.bigQuery).allSatisfy { !$0.contains("sales-prod") })
        #expect(ConnectionMask(ConnectionServiceTests.turso).message(of: .connection("bookings.turso.io refused it")) == "<server> refused it")
    }

    /// In GoogleSQL the project comes before a point, and in legacy SQL before a colon.
    @Test(arguments: [
        ("The view “acme-prod-1234.sales.v” uses legacy SQL.", "The view “<project>.sales.v” uses legacy SQL."), ("Table acme-prod-1234.sales.v was not found", "Table <project>.sales.v was not found"),
        ("Table acme-prod-1234:sales.v", "Table <project>:sales.v"), ("It is acme-prod-1234.", "It is <project>."), ("acme-prod-12345.a and my-acme-prod-1234.b", "acme-prod-12345.a and my-acme-prod-1234.b"),
        ("acme-prod-1234_old", "acme-prod-1234_old"),
    ])
    func hidesTheProjectBeforeAnotherName(_ message: String, _ expected: String) {
        let mask = ConnectionMask(ConnectionConfig(name: "Sales", engine: .bigquery, service: .bigQuery(BigQueryProject(project: "acme-prod-1234"))))
        for subject in [ConnectionMask.Subject.connection, .statement] where message.contains("“") || subject == .statement { #expect(mask.hide(in: message, subject) == expected) }
    }

    /// The CLI of AWS says who is logged in, and the connection does not know it.
    @Test func hidesTheAccountOfAWS() {
        var connection = ConnectionConfig(name: "Shop", engine: .postgres, hosts: [HostPort(host: "db.example.com", port: 5432)], username: "app")
        let text = "User: arn:aws:iam::123456789012:user/frami is not authorized to perform: sts:AssumeRole on resource: arn:aws-us-gov:iam::210987654321:role/admin. Open https://acme.awsapps.com/start for 123456789012."
        #expect(ConnectionMask(connection).hide(in: text, .statement) == text, "without a login of AWS it can be data")
        for isForAgents in [false, true] {
            connection.authentication = isForAgents ? nil : .awsIAM(AWSIdentity())
            connection.agentCredentials = isForAgents ? AgentCredentials(username: "agent", authentication: .awsIAM(AWSIdentity())) : nil
            let mask = ConnectionMask(connection)
            #expect(mask.message(of: .authentication(text)) == "User: arn:aws:iam::<account> is not authorized to perform: sts:AssumeRole on resource: arn:aws-us-gov:iam::<account>. "
                + "Open https://<account>/start for <account>.")
            #expect(mask.hide(in: "(arn:aws:sts::123456789012:assumed-role/Admin/ada@example.com) 123456789012", .statement) == "(arn:aws:sts::<account>) 123456789012")
            for odd in ["arn:", "arn:aws", "arn:aws:iam:", "arn:::::", "arn:aws:iam::", "arn::::."] { _ = mask.hide(in: odd, .connection) }
        }
    }

    @Test func hidesWhoLogsIn() {
        let config = ConnectionServiceTests.full
        #expect(Set(hidden("app@sales.iam.gserviceaccount.com cannot act as reader@sales.iam.gserviceaccount.com in quota-project", config))
            == ["<user> cannot act as <user> in <project>"])
        #expect(Set(hidden("password authentication failed for user \"agent\"", config)) == ["password authentication failed for user \"<user>\""])
        #expect(ConnectionMask(config).message(of: .authentication("The profile prod is not in the settings of aws.")) == "The profile <profile> is not in the settings of aws.")
    }
}
