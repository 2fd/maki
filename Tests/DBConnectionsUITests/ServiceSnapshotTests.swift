import DBCore
import DBDesign
import DBStore
import SwiftUI
import Testing
@testable import DBConnectionsUI

/// The form of each service, for a person to look at.
extension WindowTests {
    @MainActor @Suite
    struct ServiceSnapshotTests {
        private func draw(_ name: String, height: CGFloat, _ form: ConnectionFormModel) async throws {
            try await snapshot("service-\(name)", size: CGSize(width: 600, height: height)) { ConnectionForm(form) }
        }

        private func form(_ text: String? = nil) async throws -> ConnectionFormModel {
            let form = try await Fixture().form()
            if let text { form.read(text) }
            return form
        }

        @Test func sqlite() async throws {
            let form = try await form("/Users/ada/Library/Application Support/Notes/notes.sqlite")
            form.fields.server.file.isImmutable = true
            try await draw("sqlite", height: 860, form)
            let empty = try await self.form()
            empty.change(to: .sqlite)
            empty.save()
            try await draw("sqlite-empty", height: 800, empty)
        }

        @Test func d1() async throws {
            let form = try await form("CLOUDFLARE_ACCOUNT_ID=\(Samples.account)\nCLOUDFLARE_DATABASE_ID=\(Samples.database)")
            try await draw("d1-missing", height: 940, form)
            form.fields.server.login[tokenOf: .d1] = Samples.token
            form.fields.hasAgentLogin = true
            form.fields.name = "Shop at the edge"
            try await draw("d1", height: 1060, form)
        }

        @Test func turso() async throws {
            let form = try await form("libsql://shop-acme.turso.io?authToken=a.b.c&remote_encryption_key=c2VjcmV0")
            form.fields.hasAgentLogin = true
            try await draw("turso", height: 1100, form)
            let local = try await self.form()
            local.change(to: .turso)
            local.read("http://db.example.com:8080")
            local.fields.server.login[tokenOf: .turso] = "a.b.c"
            local.save()
            try await draw("turso-clear-text", height: 1000, local)
        }

        @Test func bigQuery() async throws {
            let form = try await form("bigquery://acme-analytics/sales?location=EU")
            form.fields.limit.amount = "5"
            form.fields.hasAgentLogin = true
            form.fields.agentLogin.impersonates = true
            form.fields.agentLogin.impersonatedAccount = Samples.reader
            try await draw("bigquery-gcloud", height: 1420, form)
            let key = try await self.form(Samples.keyFile)
            try await draw("bigquery-key", height: 1080, key)
            let missing = try await self.form("jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme;OAuthType=0;OAuthPvtKeyPath=/key.json;")
            try await draw("bigquery-missing", height: 1080, missing)
        }

        @Test func postgresWithIAM() async throws {
            let form = try await form("postgres://ada@shop.cluster-c9x2.us-east-1.rds.amazonaws.com:5432/shop")
            form.chooseMethod(.awsIAM, for: .user)
            form.fields.server.usesSSH = true
            form.fields.server.sshHost = "bastion"
            try await draw("postgres-iam", height: 1300, form)
        }

        @Test func postgresWithCertificates() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            form.read("postgres://ada:pw@one.example.com,two.example.com/shop?sslmode=verify-full&sslcert=/etc/client.crt&sslkey=/etc/client.key&channel_binding=require&target_session_attrs=read-write")
            try await draw("postgres-named-certificate", height: 1420, form)
            try form.fields.server.addCertificate([Data(Samples.certificate.utf8), Data(Samples.encryptedKey.utf8)])
            form.fields.server.certificate.passphrase = Samples.passphrase
            form.fields.server.parameters = []
            form.fields.hasAgentLogin = true
            (form.fields.agentLogin.username, form.fields.agentLogin.password) = ("agent_reader", "x")
            fixture.sessions.set { $0.guarantee = .server(reason: "The user of agents can only read, and PostgreSQL runs each query in a read-only transaction.") }
            form.runTest()
            await wait(for: "the test") { form.testState != .running }
            try await draw("postgres-certificate", height: 1480, form)
        }

        @Test func socketAndHalfACertificate() async throws {
            let form = try await form("postgres:///shop?host=/cloudsql/acme:europe-west1:shop&user=ada&password=pw")
            try await draw("postgres-socket", height: 1000, form)
            let half = try await self.form("mongodb+srv://ada:pw@cluster0.ab1cd.mongodb.net/shop")
            try half.fields.server.addCertificate([Data(Samples.certificate.utf8)])
            half.fields.hasAgentLogin = true
            try await draw("mongodb-atlas", height: 1360, half)
        }

        @Test func alternatives() async throws {
            let folder = try TemporaryFolder(), form = try await form()
            let block = { (name: String, id: String) in "[[d1_databases]]\ndatabase_name = \"\(name)\"\ndatabase_id = \"\(id)\"\n" }
            await form.take(.file(try folder.file("wrangler.toml", "account_id = \"\(Samples.account)\"\n" + block("shop", Samples.database)
                + block("stats", "22222222-2222-4333-8444-555555555555")))).value
            try await draw("d1-alternatives", height: 720, form)
        }

        @Test func anotherAddressBehindTheName() async throws {
            var connection = makeConnection("Shop")
            connection.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
            let form = try await Fixture([connection]).form(editing: "Shop")
            form.read("postgres://ada:new@db.example.com:5432/shop?hostaddr=203.0.113.6&sslmode=require")
            try await draw("postgres-address", height: 1200, form)
            let mongo = try await self.form("mongodb://ada:pw@db.internal:27017/shop")
            mongo.fields.hasAgentLogin = true
            try await draw("mongodb-guide", height: 1220, mongo)
        }

        @Test func agentsThatCanRunNothing() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            form.read("mysql://ada:pw@aws.connect.psdb.cloud/shop?sslaccept=strict")
            form.fields.hasAgentLogin = true
            (form.fields.agentLogin.username, form.fields.agentLogin.password) = ("agent_reader", "x")
            fixture.sessions.set {
                $0.info = ServerInfo(product: "PlanetScale", version: "8.0.34")
                $0.guarantee = .nothingRuns(reason: "PlanetScale for MySQL, and any other Vitess, does not say whether a transaction is read-only, so nothing can run in a session that only reads.")
            }
            form.runTest()
            await wait(for: "the test") { form.testState != .running }
            try await draw("mysql-planetscale", height: 1240, form)
        }

        @Test func agentsThatCannotConnect() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            form.read("redis://default:pw@cache.example.com:6379/0")
            form.fields.hasAgentLogin = true
            form.fields.agentLogin.username = "agent_reader"
            fixture.sessions.set { $0.agentError = .authentication("WRONGPASS invalid username-password pair or user is disabled.") }
            form.runTest()
            await wait(for: "the test") { form.testState != .running }
            try await draw("redis-agents", height: 1240, form)
        }

        @Test func listOfServices() async throws {
            let google = Authentication.google(GoogleCredentials(source: .authorizedUser))
            let fixture = try await Fixture([
                makeService("Notes", .file(SQLiteFile(path: "/Users/ada/Documents/notes.db")), environment: .local, access: .readWrite),
                makeService("Edge cache", .d1(D1Database(accountID: Samples.account, databaseID: Samples.database)), token: "x", environment: .production),
                makeService("Bookings", .libSQL, host: HostPort(host: "bookings-acme.turso.io", port: 443), token: "x", environment: .staging),
                makeService("Sales", .bigQuery(BigQueryProject(project: "acme-analytics", dataset: "sales", location: "EU")), authentication: google, environment: .production),
                makeConnection("Shop", engine: .mysql),
            ])
            try await snapshot("service-list", size: CGSize(width: 860, height: 520)) { ConnectionsView(fixture.model) }
        }
    }
}
