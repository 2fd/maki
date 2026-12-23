import DBCore
import DBStore
import Foundation
import Testing
@testable import DBConnectionsUI

/// The form of the services: what is pasted, dropped and chosen, and what a test says about agents.
@MainActor @Suite
struct ServiceFormTests {
    private func form() async throws -> ConnectionFormModel { try await Fixture().form() }

    // MARK: What the panels leave out (SVC-3)

    @Test(arguments: [
        ("postgres://postgres:[YOUR-PASSWORD]@db.abc.supabase.co:5432/postgres", FormField.password),
        ("postgres://<username>:pw@db.example.com/shop", .username),
        ("mongodb+srv://ada:<db_password>@cluster0.ab1cd.mongodb.net/", .password),
        ("CLOUDFLARE_ACCOUNT_ID=\(Samples.account)\nCLOUDFLARE_DATABASE_ID=\(Samples.database)", .token),
        ("CLOUDFLARE_ACCOUNT_ID=\(Samples.account)\nCLOUDFLARE_D1_TOKEN=\(Samples.token)", .databaseID),
        ("libsql://shop-acme.turso.io", .token),
        ("jdbc:bigquery://https://www.googleapis.com/bigquery/v2:443;ProjectId=acme;OAuthType=0;OAuthPvtKeyPath=/key.json;", .login(.key)),
        ("sqlite:///./dev.db", .file),
        ("postgres://ada:pw@db.example.com/shop?sslmode=verify-ca&sslrootcert=./ca.pem", .caCertificate),
        ("postgres://ada:pw@db.example.com/shop?sslmode=verify-full&sslcert=client.crt&sslkey=client.key", .clientCertificate),
    ])
    func whatIsMissingGetsTheFocus(_ text: String, _ field: FormField) async throws {
        let form = try await form()
        form.read(text)
        guard case .applied = form.paste else { Issue.record("\(form.paste)"); return }
        #expect(form.focusRequest == field)
        #expect(form.missingFields == [field])
    }

    @Test func theMarkGoesAwayWhenTheUserFillsItIn() async throws {
        let form = try await form()
        form.read("mongodb+srv://<username>:<db_password>@cluster0.ab1cd.mongodb.net/")
        #expect(form.missingFields == [.username, .password] && form.focusRequest == .username)
        form.fields.server.login.username = "ada"
        #expect(form.missingFields == [.password])
        form.change(to: .postgres)
        #expect(form.missingFields.isEmpty)
    }

    @Test func thePiecesOfD1ArePastedOneByOne() async throws {
        let form = try await form()
        form.read("https://dash.cloudflare.com/\(Samples.account)/workers/d1/databases/\(Samples.database)")
        #expect(form.kind == .d1 && form.missingFields == [.token])
        form.read(Samples.token)
        #expect(form.fields.server.d1 == D1Database(accountID: Samples.account, databaseID: Samples.database) && form.fields.server.login[tokenOf: .d1] == Samples.token)
        #expect(form.missingFields.isEmpty && form.focusRequest == .name)
    }

    @Test func whatTheUserChoseHelpsToReadTheText() async throws {
        let form = try await form()
        form.read("http://127.0.0.1:8080")
        guard case .failed = form.paste else { Issue.record("nothing says what it is"); return }
        form.change(to: .turso)
        form.read("http://127.0.0.1:8080")
        #expect(form.fields.server.host == "127.0.0.1" && form.fields.server.port == "8080" && form.fields.server.tlsMode == .disable)

        // Without pasting it again.
        let another = try await self.form()
        another.read("http://127.0.0.1:8080")
        another.change(to: .mysql)
        #expect(another.fields.server.host.isEmpty)
        another.change(to: .turso)
        #expect(another.fields.server.host == "127.0.0.1" && another.kind == .turso && another.pasteText.isEmpty)
    }

    @Test func aFileWithSeveralDatabasesLetsTheUserChoose() async throws {
        let folder = try TemporaryFolder(), form = try await form()
        let second = "22222222-2222-4333-8444-555555555555"
        let wrangler = """
        account_id = "\(Samples.account)"
        [[d1_databases]]
        database_name = "shop"
        database_id = "\(Samples.database)"
        [[d1_databases]]
        database_name = "stats"
        database_id = "\(second)"
        """
        await form.take(.file(try folder.file("wrangler.toml", wrangler))).value
        #expect(form.pasteSource == "the file" && form.alternatives.map(\.name) == ["shop", "stats"] && form.fields.name == "shop")
        form.fields.server.login[tokenOf: .d1] = Samples.token
        form.chooseAlternative(1)
        #expect(form.alternative == 1 && form.fields.name == "stats" && form.fields.server.d1.databaseID == second && form.fields.server.login[tokenOf: .d1] == Samples.token)
        form.chooseAlternative(7)
        #expect(form.alternative == 1)
    }

    @Test func severalLinesNeverGoToOneField() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        fixture.clipboard = "CLOUDFLARE_ACCOUNT_ID=\(Samples.account)\nCLOUDFLARE_DATABASE_ID=\(Samples.database)\n"
        #expect(form.handlePasteShortcut(in: .name, isEditingText: true) && form.kind == .d1)
        fixture.clipboard = "\(Samples.token)\n"
        #expect(!form.handlePasteShortcut(in: .token, isEditingText: true), "it is for that field")
    }

    // MARK: Files

    @Test func aDroppedDatabaseBecomesAConnection() async throws {
        let folder = try TemporaryFolder(), fixture = try await Fixture()
        let file = try folder.file("my shop.weird", Data("SQLite format 3\0".utf8) + Data(count: 84))
        await fixture.model.newConnection(from: DroppedItem(file)).value
        let form = try #require(fixture.model.form)
        #expect(form.kind == .sqlite && form.fields.server.file.path == file.path(percentEncoded: false) && form.focusRequest == .name)
        await form.save().value
        let saved = try #require(fixture.repository.all.first)
        #expect(saved.service == .file(SQLiteFile(path: file.path(percentEncoded: false))) && saved.environment == .local && saved.agentCredentials == nil)
        // By its name when the content says nothing, as in an encrypted one. The driver explains what is wrong with it.
        await fixture.model.newConnection(from: DroppedItem(try folder.file("shop.sqlite", Data(repeating: 7, count: 100)))).value
        #expect(fixture.model.form?.fields.server.file.path.hasSuffix("/shop.sqlite") == true)
    }

    @Test func droppedTextFilesAreRead() async throws {
        let folder = try TemporaryFolder(), fixture = try await Fixture()
        await fixture.model.newConnection(from: DroppedItem(try folder.file("app.env", "# database\nexport DATABASE_URL='postgres://ada:pw@db.example.com/shop'\nPORT=3000\n"))).value
        #expect(fixture.model.form?.fields.server.host == "db.example.com" && fixture.model.form?.fields.server.login.password == "pw")
        fixture.model.form?.cancel()
        await fixture.model.newConnection(from: DroppedItem(try folder.file("key.json", Samples.keyFile))).value
        let form = try #require(fixture.model.form)
        #expect(form.kind == .bigquery && form.fields.server.login.key == Samples.serviceAccount && form.fields.server.bigQuery.project == "acme-analytics")
        #expect(form.fields.config(id: UUID(), among: [])?.authentication == .google(GoogleCredentials(source: .serviceAccount(Samples.serviceAccount))))
    }

    @Test func droppedTextAndLinksAreReadAsPasted() async throws {
        let fixture = try await Fixture()
        await fixture.model.newConnection(from: .text("redis://cache:6380")).value
        #expect(fixture.model.form?.fields.server.host == "cache")
        #expect(DroppedItem(try #require(URL(string: "libsql://shop-acme.turso.io"))) == .text("libsql://shop-acme.turso.io"))
    }

    @Test func whatFinderAndBrowsersGiveIsUnderstood() async throws {
        let folder = try TemporaryFolder(), file = try folder.file("shop.db", "x")
        for (object, expected) in [(file as NSURL, DroppedItem.file(file)), (NSURL(string: "libsql://shop.turso.io") ?? NSURL(), .text("libsql://shop.turso.io")),
                                   ("redis://cache" as NSString, .text("redis://cache"))] as [(any NSItemProviderWriting, DroppedItem)] {
            let provider = NSItemProvider(object: object)
            let item = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadTransferable(type: DroppedItem.self) { continuation.resume(with: $0) }
            }
            #expect(item == expected)
        }
    }

    @Test func filesThatAreNotAConnectionAreExplained() async throws {
        let folder = try TemporaryFolder(), form = try await form()
        let pipe = folder.url.appending(path: "pipe")
        #expect(mkfifo(pipe.path(percentEncoded: false), 0o600) == 0)
        let files = [folder.url, pipe, folder.url.appending(path: "missing.db"), try folder.file("photo.bin", Data([0, 1, 2])), try folder.file("notes.txt", "hunter2 is my password"),
                     try folder.file("long.txt", String(repeating: "a", count: 70_000)), try folder.file("broken.json", Samples.keyFile.replacing("BEGIN PRIVATE", with: "BEGIN BROKEN"))]
        for file in files {
            await form.take(.file(file)).value
            guard case .failed(let reason) = form.paste else { Issue.record("\(file.lastPathComponent) was taken"); continue }
            #expect(!reason.contains("hunter2") && !reason.contains("MIG"))
            #expect(form.pasteText.isEmpty, "what a file has inside is not for the screen")
        }
        #expect(form.fields == ConnectionFields())
    }

    @Test func choosingADatabaseFile() async throws {
        let form = try await form()
        form.change(to: .sqlite)
        form.fields.server.file.isReadOnly = true
        form.takeDatabase(URL(filePath: "/tmp/a shop.db"))
        #expect(form.fields.server.file == SQLiteFile(path: "/tmp/a shop.db", isReadOnly: true) && form.problems.isEmpty)
        form.takeDatabase(URL(filePath: "/tmp/key.json"))
        #expect(form.problems[.file] != nil && form.fields.server.file.path == "/tmp/a shop.db")
        form.fields.server.file.isReadOnly = false
        #expect(form.problems.isEmpty)
    }

    @Test func aKeyForTheUserAndAnotherForAgents() async throws {
        let folder = try TemporaryFolder(), form = try await form()
        let file = try folder.file("key.json", Samples.keyFile)
        form.change(to: .bigquery)
        form.fields.server.bigQuery.project = "acme-data"
        await form.takeKey(file, for: .user).value
        #expect(form.fields.server.login.key?.email == Samples.reader && form.fields.server.bigQuery.project == "acme-data")
        await form.takeKey(try folder.file("other.json", "{}"), for: .agents).value
        #expect(form.problems[.agentLogin(.key)] != nil && form.fields.agentLogin.key == nil)
        await form.takeKey(file, for: .agents).value
        #expect(form.fields.agentLogin.key?.email == Samples.reader && form.fields.agentLogin.method == .serviceAccountKey && form.problems.isEmpty)
        // On the form it is a login too, and not another connection.
        form.fields.server.bigQuery.dataset = "sales"
        form.fields.server.login.key = nil
        await form.take(.file(file)).value
        #expect(form.fields.server.bigQuery == .init(project: "acme-data", dataset: "sales") && form.fields.server.login.key != nil && form.paste == .applied(notes: []))
    }

    @Test func theCertificatesThatTheTextNamesAreChosen() async throws {
        let folder = try TemporaryFolder(), form = try await form()
        form.read("postgres://ada:pw@db.example.com/shop?sslmode=verify-full&sslcert=client.crt&sslkey=client.key&sslpassword=\(Samples.passphrase)&application_name=web")
        #expect(form.fields.server.namedCertificate?.certificate == "client.crt")
        form.runTest()
        #expect(form.testState == .idle && form.problems[.parameters] != nil, "it would log in without the certificate")
        await form.takeCertificate([try folder.file("a.crt", Samples.certificate)]).value
        #expect(form.fields.server.certificate.problem != nil && form.missingFields == [.clientCertificate])
        await form.takeCertificate([try folder.file("a.key", Samples.encryptedKey)]).value
        #expect(form.fields.server.parameters.map(\.key) == ["application_name"] && form.missingFields.isEmpty && form.problems.isEmpty)
        #expect(form.fields.server.certificate.passphrase == Samples.passphrase)
        let identity = try #require(form.fields.config(id: UUID(), among: [])?.tls.clientIdentity)
        #expect(identity.passphrase == Samples.passphrase && identity.certificate == Data(Samples.certificate.utf8))
        await form.takeCertificate([try folder.file("b.txt", "hello")]).value
        #expect(form.problems[.clientCertificate] != nil && form.fields.server.certificate.identity == identity)
    }

    @Test func aDroppedCertificateTurnsTLSOn() async throws {
        let folder = try TemporaryFolder(), form = try await form()
        let file = try folder.file("X509-cert.pem", Samples.certificate + "\n" + Samples.key)
        form.change(to: .mongodb)
        await form.take(.file(file)).value
        #expect(form.fields.server.certificate.identity != nil && form.fields.server.tlsMode == .verifyFull && form.focusRequest == .clientCertificate)
        form.change(to: .d1)
        await form.take(.file(file)).value
        guard case .failed = form.paste else { Issue.record("D1 has no certificates"); return }
    }

    // MARK: Parameters that protect (SVC-2)

    @Test func aParameterThatNobodyAppliesStopsTheConnection() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read("redis://cache:6379/0?socks_proxy_host=proxy.example.com")
        #expect(form.fields.server.parameterProblems.keys.contains("socks_proxy_host"))
        form.runTest()
        await form.save().value
        #expect(fixture.sessions.opened.isEmpty && fixture.repository.all.isEmpty && form.problems[.parameters] != nil)
        form.fields.server.parameters = []
        await form.save().value
        #expect(fixture.repository.all.count == 1)
    }

    // MARK: Logins

    @Test func choosingIAMTurnsOnTheTLSThatItNeeds() async throws {
        let form = try await form()
        form.fields.server.host = "shop.cluster-1.us-east-1.rds.amazonaws.com"
        form.chooseMethod(.awsIAM, for: .user)
        #expect(form.fields.server.tlsMode == .verifyFull && form.fields.server.login.method == .awsIAM)
        form.fields.server.tlsMode = .prefer
        form.chooseMethod(.googleIAM, for: .agents)
        #expect(form.fields.server.tlsMode == .verifyFull && form.fields.agentLogin.method == .googleIAM)
    }

    @Test func pastingAnotherServerRemovesTheLoginOfAgentsAndSaysSo() async throws {
        var connection = makeConnection("Shop")
        connection.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        let form = try await Fixture([connection]).form(editing: "Shop")
        form.read("postgres://ada:new@db.example.com:5432/shop")
        #expect(form.fields.hasAgentLogin)
        form.read("postgres://ada:new@other.example.com/shop")
        guard case .applied(let notes) = form.paste else { Issue.record("\(form.paste)"); return }
        #expect(!form.fields.hasAgentLogin && notes.contains { $0.contains("login of agents") })
    }

    /// The name of the host is only what people read: the login goes to the address.
    @Test func theSameHostWithAnotherAddressIsAnotherServer() async throws {
        var connection = makeConnection("Shop", host: "db.example.com")
        connection.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        connection.tls.clientIdentity = ClientIdentity(format: .pem, certificate: Data(Samples.certificate.utf8), privateKey: Data(Samples.key.utf8))
        for name in ["hostaddr", "HOST_ADDR"] {
            let form = try await Fixture([connection]).form(editing: "Shop")
            form.read("postgres://ada:new@db.example.com:5432/shop?\(name)=203.0.113.6&sslmode=require")
            guard case .applied(let notes) = form.paste else { Issue.record("\(form.paste)"); return }
            #expect(!form.fields.hasAgentLogin && form.fields.server.certificate.isEmpty)
            #expect(notes.contains { $0.contains("login of agents") } && notes.contains { $0.contains("203.0.113.6") })
            // Now it is the one of the form, and going back to the name is a change too.
            form.fields.hasAgentLogin = true
            form.read("postgres://ada:new@db.example.com:5432/shop?\(name)=203.0.113.6")
            #expect(form.fields.hasAgentLogin)
            form.read("postgres://ada:new@db.example.com:5432/shop")
            #expect(!form.fields.hasAgentLogin)
        }
    }

    /// The token of Cloudflare opens every database of the account.
    @Test func aTokenStaysInItsService() async throws {
        let form = try await form()
        form.read("d1://\(Samples.account)/\(Samples.database)?token=\(Samples.token)")
        form.fields.hasAgentLogin = true
        form.fields.agentLogin[tokenOf: .d1] = Samples.token + "1"
        form.change(to: .turso)
        form.editHost("db.example.net")
        #expect(form.fields.server.login[tokenOf: .turso].isEmpty && form.fields.agentLogin[tokenOf: .turso].isEmpty)
        #expect(form.fields.problems(among: [])[.agentLogin(.token)] != nil, "agents never go in without the one that they need")
        form.fields.hasAgentLogin = false
        let config = try #require(form.fields.config(id: UUID(), among: []))
        #expect(config.password == nil && config.hosts == [HostPort(host: "db.example.net", port: 443)])
        form.change(to: .d1)
        #expect(form.fields.server.login[tokenOf: .d1] == Samples.token && form.fields.agentLogin[tokenOf: .d1] == Samples.token + "1", "a look at another service loses nothing")
    }

    /// Somebody can point a link to another file later, so agents and copies do not follow one (LITE-3).
    @Test func aLinkToADatabaseIsSavedAsTheFile() async throws {
        let folder = try TemporaryFolder(), fixture = try await Fixture()
        let file = try folder.file("shop.db", Data("SQLite format 3\0".utf8) + Data(count: 84)), link = folder.url.appending(path: "current.db")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let form = try fixture.form()
        form.read(link.path(percentEncoded: false))
        await form.save().value
        guard case .file(let saved) = try #require(fixture.repository.all.first).service else { Issue.record("not a file"); return }
        #expect(saved.path.hasSuffix("/shop.db") && !saved.path.contains("current.db"))
        #expect(SQLiteFile(path: "/tmp/nothing-here.db").withoutLinks().path == "/tmp/nothing-here.db")
        #expect(saved.withoutLinks() == saved)
    }

    @Test func theLoginOfAgentsIsSaved() async throws {
        let fixture = try await Fixture([makeConnection("Shop")])
        let form = try fixture.form(editing: "Shop")
        form.fields.hasAgentLogin = true
        (form.fields.agentLogin.username, form.fields.agentLogin.password) = ("agent", "agent-secret")
        #expect(!form.changesAgentLogin, "agents had none")
        await form.save().value
        #expect(fixture.repository.all.first?.agentCredentials == AgentCredentials(username: "agent", password: "agent-secret"))
        let again = try fixture.form(editing: "Shop")
        #expect(!again.changesAgentLogin)
        again.fields.agentLogin.password = "other"
        #expect(again.changesAgentLogin)
        again.fields.agentLogin.password = "agent-secret"
        again.fields.hasAgentLogin = false
        #expect(again.changesAgentLogin)
    }

    // MARK: Limit of BigQuery (BQ-3)

    @Test func aHigherLimitIsToldBeforeSaving() async throws {
        let place = ConnectionService.bigQuery(BigQueryProject(project: "acme"))
        var connection = makeService("Sales", place, authentication: .google(GoogleCredentials(source: .authorizedUser)))
        connection.limits = QueryLimits(bytesPerQuery: 5 << 30)
        let form = try await Fixture([connection]).form(editing: "Sales")
        #expect(!form.raisesLimit && form.fields.limit.amount == "5")
        for (amount, isRaise) in [("6", true), ("5", false), ("0.5", false), ("", false)] {
            form.fields.limit.amount = amount
            #expect(form.raisesLimit == isRaise, "\(amount)")
        }
        let new = try await self.form()
        new.fields.limit.amount = "2"
        #expect(!new.raisesLimit, "it means nothing for a server")
        new.change(to: .bigquery)
        #expect(new.raisesLimit)
        new.fields.limit.amount = "1"
        #expect(!new.raisesLimit)
    }

    // MARK: Who guarantees the read-only (D14)

    @Test func onlyATestCanSayThatTheServerRefusesChanges() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read("postgres://ada:pw@db.example.com/shop")
        #expect(form.guarantee == nil)
        fixture.sessions.set { $0.guarantee = .server(reason: "The user can only read.") }
        form.runTest()
        await wait(for: "the test") { form.testState != .running }
        #expect(form.guarantee == .server(reason: "The user can only read."))
        #expect(ReadOnlyGuarantee.nothingRuns(reason: "x").isByServer == false)
        #expect(fixture.sessions.purposes == [.interactive(readOnly: false), .agent(readOnly: true)])
        form.fields.name = "Other"
        #expect(form.guarantee != nil)
        // Another login of agents is another answer.
        form.fields.hasAgentLogin = true
        #expect(form.guarantee == nil && form.testState == .idle)
    }

    @Test func withoutAgentsTheTestOpensOneSession() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read("postgres://ada:pw@db.example.com/shop")
        form.fields.agentAccess = .off
        form.runTest()
        await wait(for: "the test") { form.testState != .running }
        #expect(fixture.sessions.purposes == [.interactive(readOnly: false)] && form.guarantee == nil)
    }

    @Test func agentsThatCannotLogInAreTold() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read("postgres://ada:pw@db.example.com/shop")
        fixture.sessions.set { $0.agentError = .authentication("The password of agent is not right.") }
        form.runTest()
        await wait(for: "the test") { form.testState != .running }
        guard case .succeeded(let report) = form.testState, case .failed(let failure) = report.agents else { Issue.record("\(form.testState)"); return }
        #expect(failure.message.contains("agent") && form.guarantee == nil)
    }

    // MARK: Window

    @Test func whatIsCopiedHasTheNameOfItsSecret() async throws {
        let fixture = try await Fixture([makeService("edge", .d1(D1Database(accountID: Samples.account, databaseID: Samples.database)), token: Samples.token)])
        let id = try fixture.id("edge")
        fixture.model.copyConnectionString(id)
        #expect(fixture.model.notice == "Connection string copied without the token" && fixture.copied.first?.text.contains(Samples.token) == false)
        fixture.model.copyConnectionStringWithPassword(id)
        let question = try #require(fixture.model.question)
        #expect(question.title.contains("token") && question.confirmation == "Copy with token" && question.message.contains("token"))
        var mutual = makeConnection("mutual", password: nil)
        mutual.ssh = SSHConfig(host: "bastion")
        mutual.tls.clientIdentity = ClientIdentity(format: .pem, certificate: Data(Samples.certificate.utf8), privateKey: Data(Samples.key.utf8))
        let other = try await Fixture([mutual])
        other.model.copyConnectionString(mutual.id)
        #expect(other.model.notice == "Connection string copied without the SSH tunnel and the client certificate")
    }
}
