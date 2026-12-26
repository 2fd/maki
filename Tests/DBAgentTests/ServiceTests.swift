import CryptoKit
import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// Connections that are not a server, and logins that are only for agents.
struct ServiceTests {
    private static let file = ConnectionConfig(name: "Notes", engine: .sqlite, alias: "notes", service: .file(SQLiteFile(path: "/private/notes.db")))

    private func request(_ connection: ConnectionConfig) -> ApprovalRequest {
        let date = Date(timeIntervalSince1970: 0)
        return ApprovalRequest(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)), receivedAt: date, expiresAt: date, peer: StubInspector.peer, connection: connection, database: nil,
                               operation: .query(statement: "SELECT 1"), access: .readOnly, assessment: StatementAssessment(kind: .read, statementCount: 1), reason: nil, rowLimit: 1)
    }

    /// APR-8: where it goes, who logs in and what it can cost are part of what the user approved.
    @Test func theApprovalIsBoundToEveryFieldOfAService() {
        let changes: [(inout ConnectionConfig) -> Void] = [
            { $0.service = .file(SQLiteFile(path: "/private/other.db")) }, { $0.service = .file(SQLiteFile(path: "/private/notes.db", isReadOnly: true)) },
            { $0.service = .file(SQLiteFile(path: "/private/notes.db", isImmutable: true)) }, { $0.service = .file(SQLiteFile(path: "/private/notes.db", mark: "1-2")) }, { $0.service = .file(SQLiteFile(path: "/private/notes.db", mark: "1-3")) }, { $0.service = .d1(D1Database(accountID: "a", databaseID: "b")) },
            { $0.service = .bigQuery(BigQueryProject(project: "p")) }, { $0.service = .bigQuery(BigQueryProject(project: "p", billingProject: "q")) },
            { $0.service = .bigQuery(BigQueryProject(project: "p", location: "EU")) }, { $0.service = nil },
            { $0.authentication = .awsIAM(AWSIdentity(profile: "a")) }, { $0.authentication = .googleIAM(GoogleIdentity(account: "a")) },
            { $0.authentication = .google(GoogleCredentials(source: .authorizedUser)) }, { $0.authentication = .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: "a")) },
            { $0.authentication = .google(GoogleCredentials(source: .serviceAccount(ServiceAccountKey(email: "a", keyID: "b", privateKey: "c")))) },
            { $0.authentication = .google(GoogleCredentials(source: .serviceAccount(ServiceAccountKey(email: "a", keyID: "b", privateKey: "d")))) },
            { $0.agentCredentials = AgentCredentials() }, { $0.agentCredentials = AgentCredentials(password: "a") }, { $0.limits = QueryLimits(bytesPerQuery: 1) },
            { $0.tls.clientIdentity = ClientIdentity(format: .pem, certificate: Data([1])) }, { $0.tls.clientIdentity = ClientIdentity(format: .pem, certificate: Data([1]), passphrase: "a") },
        ]
        var digests: Set = [request(Self.file).digest]
        for change in changes {
            var other = Self.file
            change(&other)
            digests.insert(request(other).digest)
        }
        #expect(digests.count == changes.count + 1)
        #expect(request(Self.file).digest == request(Self.file).digest)
    }

    /// A path in `--database` would open any file of the user.
    @Test func anAgentCannotChooseAnotherFile() async throws {
        let harness = Harness([Self.file])
        #expect(await failure { try await harness.query("SELECT 1", on: "notes", database: "/private/other.db") } == AgentError(.unsupported, "SQLite has a single database."))
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: ["SQLite has a single database."]))
    }

    /// APR-8: another file at the same path is not what the user approved. The driver compares the mark, so it has to get it.
    @Test func theApprovalIsForTheFileThatIsThere() async throws {
        let harness = Harness([Self.file]), marks = Mutex(0)
        harness.sessions.onMark { config in
            guard case .file(var file) = config.service else { return config }
            file.mark = "1-\(marks.withLock { $0 += 1; return $0 })"
            var config = config
            config.service = .file(file)
            return config
        }
        harness.authority.approveAll()
        // The mark says nothing about the settings of the connection, so it is not a change in them.
        _ = try await harness.query("SELECT 1", on: "notes")
        #expect(harness.sessions.opened.map(\.config.service) == [.file(SQLiteFile(path: "/private/notes.db", mark: "1-1"))])
        let folder = TemporaryFolder().create(), file = try OpenFile(folder.path + "notes.db", "", O_WRONLY)
        _ = try await harness.dump(.dump(), on: "notes", to: file.file)
        #expect(harness.dumps.configs.map(\.service) == [.file(SQLiteFile(path: "/private/notes.db", mark: "1-2"))])
        #expect(harness.authority.window.questions.map(\.connection.service) == [.file(SQLiteFile(path: "/private/notes.db", mark: "1-1")), .file(SQLiteFile(path: "/private/notes.db", mark: "1-2"))])
    }

    /// Nobody is asked about something that cannot run, and the path stays here.
    @Test func aFileThatAgentsCannotUseIsRefusedBeforeAsking() async throws {
        let harness = Harness([Self.file])
        harness.sessions.onMark { _ in throw DBError.file("The file does not exist: /private/notes.db. This app never makes one.") }
        let error = try #require(await failure { try await harness.query("SELECT 1", on: "notes") })
        #expect(error == AgentError(.connectionFailed, "The file of the connection cannot be used. The details are in the activity of \(AppIdentity.appName)."))
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.failed(message: "The file does not exist: <file>. This app never makes one."))
    }

    /// `DumpProviding` opens every session as one of an agent, and `SessionFactory` chooses the login then. So it has to get both, and know which one is
    /// which: without the ones of agents it would log in as the user (D13).
    @Test func aDumpOfAnAgentKeepsTheLoginOfAgents() async throws {
        var connection = Harness.connection()
        connection.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        let harness = Harness([connection]), folder = TemporaryFolder().create()
        let file = try OpenFile(folder.path + "shop.dump", "", O_WRONLY)
        harness.authority.approveAll()
        _ = try await harness.dump(to: file.file)
        for config in harness.dumps.configs + harness.dumps.asked.map(\.config) {
            #expect(config.agentCredentials == connection.agentCredentials && config.username == "root")
            let used = config.forSession(.agent(readOnly: true))
            #expect(used.username == "agent" && used.password == "agent-secret")
        }
        #expect(harness.dumps.configs.count == 1)
    }

    // MARK: D1

    private static let d1 = ConnectionConfig(name: "Edge", engine: .sqlite, password: "token", alias: "edge", service: .d1(D1Database(accountID: "a", databaseID: "b")))

    /// D1-2: nothing can undo it, so nothing else of agents runs until the user looks at it.
    @Test func aReadThatChangedTheDatabasePausesTheAccess() async throws {
        let harness = Harness([Self.d1, Harness.connection()])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: "D1 says that this statement changed the database (3 rows written).", code: "READ_CHANGED_DATABASE")) }
        let error = try #require(await failure { try await harness.query("SELECT 1", on: "edge") })
        #expect(error.code == .serverError && error.reasons == ["The CLI mode is paused now, until the user turns it on again."])
        #expect(await harness.policies.currentPolicy().isPaused)
        let alarm = try #require(harness.policies.alarms.withLock { $0 }.only), record = try await harness.outcome()
        #expect(alarm.kind == .readChangedDatabase && alarm.connectionName == "Edge" && alarm.requestID == record.id)
        #expect(record.outcome == .failed(message: "D1 says that this statement changed the database (3 rows written). (READ_CHANGED_DATABASE)"))
        #expect(await failure { try await harness.query() }?.code == .agentAccessPaused)
    }

    /// A dump only reads, and so does what a session asks when it opens.
    @Test(arguments: [false, true]) func theAlarmIsForEverythingThatReads(_ isDump: Bool) async throws {
        let harness = Harness([Self.d1]), changed = DBError.server(ServerError(message: "It changed.", code: "READ_CHANGED_DATABASE")), error: AgentError
        harness.authority.approveAll()
        if isDump {
            harness.dumps.onDump { _, _, _ in throw changed }
            let folder = TemporaryFolder().create(), file = try OpenFile(folder.path + "edge.sql", "", O_WRONLY)
            error = try #require(await failure { try await harness.dump(.dump(), on: "edge", to: file.file) })
        } else {
            harness.sessions.onOpen { throw changed }
            error = try #require(await failure { try await harness.query("SELECT 1", on: "edge") })
        }
        #expect(error.reasons.contains("The CLI mode is paused now, until the user turns it on again."))
        #expect(await harness.policies.currentPolicy().isPaused)
        #expect(harness.policies.alarms.withLock { $0 }.map(\.connectionName) == ["Edge"])
        #expect(try await harness.outcome().id == harness.policies.alarms.withLock { $0 }.first?.requestID)
    }

    /// Nobody hears the answer, and it has to be known anyway.
    @Test func theAlarmAlsoWorksWhenTheRequesterLeft() async throws {
        let harness = Harness([Self.d1]), isRunning = Mutex(false)
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in
            isRunning.withLock { $0 = true }
            try? await Task.sleep(for: .seconds(20))
            throw DBError.server(ServerError(message: "It changed.", code: "READ_CHANGED_DATABASE"))
        }
        let query = harness.start("SELECT 1", on: "edge")
        try await eventually("it runs") { isRunning.withLock { $0 } }
        query.cancel()
        try await eventually("the access is paused") { harness.policies.alarms.withLock { $0.count } == 1 }
    }

    @Test func otherErrorsPauseNothing() async throws {
        let harness = Harness([Self.d1])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: "READ_CHANGED_DATABASE", code: "SQLITE_ERROR")) }
        #expect(await failure { try await harness.query("SELECT 1", on: "edge") }?.reasons == [])
        #expect(await !harness.policies.currentPolicy().isPaused)
    }

    /// D1-4: the requester and the log know what it cost.
    @Test func rowsReadGoToTheRequesterAndToTheLog() async throws {
        let harness = Harness([Self.d1])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(columns: [ResultColumn(name: "n")], rows: [[.int(1)]], duration: .milliseconds(12), rowsRead: 5_400)] }
        let reply = try await harness.query("SELECT count(*) FROM orders", on: "edge")
        #expect(reply.results.map(\.rowsRead) == [5_400])
        #expect(try await harness.outcome().usage == .init(rowsRead: 5_400))
        #expect(try Rendering(reply, as: .csv, isList: false).remarks == ["1 row (12 ms, 5400 rows read)"])
        #expect(try Rendering(reply, as: .json, isList: false).output.contains(#""rowsRead": 5400"#))
    }

    /// BQ-2: the log has what the service said after the query, next to what it said before.
    @Test func dataReadGoesToTheLog() async throws {
        let harness = Harness([Harness.connection()])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(bytesRead: 5_400, bytesBilled: 10 << 20)] }
        _ = try await harness.query("SELECT 1")
        #expect(try await harness.outcome().usage == .init(bytesRead: 5_400, bytesBilled: 10 << 20))
    }

    // MARK: What each service has

    @Test func theListTellsTheServiceApartFromTheEngine() async throws {
        let bigQuery = ConnectionConfig(name: "Warehouse", engine: .bigquery, alias: "warehouse", service: .bigQuery(BigQueryProject(project: "acme")))
        let harness = Harness([Self.d1, Self.file, bigQuery, Harness.connection()])
        guard case .connections(let list) = try await harness.send(.connections) else { throw NeverHappened(description: "There is a list") }
        #expect(list.map(\.service) == [.d1, .sqlite, .postgres, .bigquery] && list.map(\.engine) == [.sqlite, .sqlite, .postgres, .bigquery])
        #expect(try Rendering(list, as: .csv).output.hasPrefix("alias,name,engine,service,environment,read,update,delete\r\nedge,Edge,sqlite,d1,local,ask,deny,deny\r\n"))
        // Nothing about where they are.
        #expect(!"\(list)".contains("acme") && !"\(list)".contains("notes.db"))
    }

    @Test(arguments: [d1, file, ConnectionConfig(name: "Turso", engine: .sqlite, hosts: [HostPort(host: "shop.turso.io", port: 443)], alias: "turso", service: .libSQL)])
    func aServiceWithOneDatabaseTakesNoOther(_ connection: ConnectionConfig) async throws {
        let harness = Harness([connection])
        let name = connection.serviceKind.displayName
        #expect(await failure { try await harness.query("SELECT 1", on: connection.alias, database: "main") } == AgentError(.unsupported, "\(name) has a single database."))
        #expect(harness.authority.window.questions.isEmpty)
    }

    @Test func inBigQueryTheDatasetGoesInTheStatement() async throws {
        let harness = Harness([ConnectionConfig(name: "Warehouse", engine: .bigquery, alias: "warehouse", service: .bigQuery(BigQueryProject(project: "acme")))])
        #expect(await failure { try await harness.query("SELECT 1", on: "warehouse", database: "shop") }?.message == "In BigQuery, write the dataset before the name of the table.")
        #expect(harness.sessions.opened.isEmpty)
        let error = await failure { try await harness.send(.run(AgentJob(connection: "warehouse", operation: .schema(object: "acme.shop.orders")))) }
        #expect(error?.message == "Write the object as dataset.table, without the project.")
    }

    @Test func aDatabaseFileIsNotForTheOtherServicesOfSQLite() throws {
        let inspection = DumpInspection(format: .sqliteDatabase, engine: .sqlite)
        let refusal = #expect(throws: Refusal.self) { try TransferChecks.check(inspection, RestoreOptions(), for: Self.d1) }
        #expect(refusal?.error.message.hasPrefix("The file is a SQLite database, and Cloudflare D1 only takes SQL.") == true)
        let other = #expect(throws: Refusal.self) { try TransferChecks.check(DumpInspection(format: .postgresCustom, engine: .postgres), RestoreOptions(), for: Self.d1) }
        #expect(other?.error.message == "The file is a dump of PostgreSQL, and this connection is Cloudflare D1.")
    }

    // MARK: A database that is open here

    /// Closing any descriptor of it would take away the locks of its session.
    @Test func aFileThatIsAnOpenDatabaseIsNotClosed() async throws {
        let folder = TemporaryFolder().create(), file = try OpenFile(folder.path + "notes.db", "data", O_RDONLY)
        var status = stat()
        #expect(fstat(file.file.rawValue, &status) == 0)
        let number = status.st_ino, isOpen = Mutex(true)
        OpenDatabases.use { descriptor in
            var status = stat()
            return fstat(descriptor.rawValue, &status) == 0 && status.st_ino == number && isOpen.withLock { $0 }
        }
        let copy = dup(file.file.rawValue)
        do { _ = OwnedDescriptor(copy) }
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(fcntl(copy, F_GETFD) >= 0)
        isOpen.withLock { $0 = false }
        try await eventually("it is closed") {
            var status = stat()
            return fstat(copy, &status) != 0 || status.st_ino != number
        }
    }

    @Test func namesOfObjectsUseTheQuotesOfTheDialect() throws {
        #expect(try SchemaReader.reference(to: "\"my table\"", engine: .sqlite) == ObjectRef(name: "my table"))
        #expect(try SchemaReader.reference(to: "shop.`my table`", engine: .bigquery) == ObjectRef(schema: "shop", name: "my table"))
    }
}
