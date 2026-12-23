import DBCore
import Foundation
import SQLite3
import Synchronization
import System
import Testing
@testable import DBDrivers

/// The connections that are not to a server with hosts and ports of its own (D12).
@Suite(.timeLimit(.minutes(1))) struct ServiceTests {
    private static let file = ConnectionConfig(name: "a", engine: .sqlite, service: .file(SQLiteFile(path: "/a.db")))
    private static let d1 = ConnectionConfig(name: "b", engine: .sqlite, password: "for-the-user", service: .d1(D1Database(accountID: "a", databaseID: "b")))
    private static let turso = ConnectionConfig(name: "c", engine: .sqlite, hosts: [HostPort(host: "c.turso.io", port: 443)], password: "for-the-user", service: .libSQL)
    private static let bigQuery = ConnectionConfig(name: "d", engine: .bigquery, service: .bigQuery(BigQueryProject(project: "p")),
                                                   authentication: .google(GoogleCredentials(source: .authorizedUser)))
    private static let services = [file, d1, turso, bigQuery]
    private let purpose = SessionPurpose.interactive(readOnly: true)

    /// Drivers that only write down what they get.
    private final class Spy: Sendable {
        struct Call: Sendable, Hashable { let driver: String, config: ConnectionConfig, purpose: SessionPurpose, timeout: Duration }
        private let log = Mutex<[Call]>([])
        var calls: [Call] { log.withLock { $0 } }
        static let answer = DBError.unsupported("Only a spy.")

        var factory: SessionFactory {
            func driver(_ name: String) -> ServiceDrivers.Connect {
                { config, purpose, timeout in
                    self.log.withLock { $0.append(Call(driver: name, config: config, purpose: purpose, timeout: timeout)) }
                    throw Self.answer
                }
            }
            return SessionFactory(connectTimeout: .seconds(7), tunnels: TunnelPool(executable: URL(filePath: "/nowhere")),
                                  services: ServiceDrivers(file: driver("file"), d1: driver("d1"), libSQL: driver("libSQL"), bigQuery: driver("bigQuery")))
        }
    }

    // MARK: Which driver, and with what

    @Test func eachServiceHasItsDriver() async throws {
        let spy = Spy(), factory = spy.factory
        for config in Self.services { #expect(try await failure { try await factory.openSession(for: config, purpose: purpose) } == Spy.answer) }
        #expect(spy.calls == zip(["file", "d1", "libSQL", "bigQuery"], Self.services).map { Spy.Call(driver: $0, config: $1, purpose: purpose, timeout: .seconds(7)) })
    }

    @Test func neverGoesAroundATunnelThatTheUserAskedFor() async throws {
        let spy = Spy(), factory = spy.factory
        for var config in Self.services {
            config.ssh = SSHConfig(host: "bastion")
            #expect(try await failure { try await factory.openSession(for: config, purpose: purpose) }
                == .unsupported("\(config.serviceKind.displayName) cannot be reached through an SSH tunnel."))
        }
        #expect(spy.calls.isEmpty)
    }

    @Test func anIncompleteConnectionGoesNowhere() async throws {
        let spy = Spy(), factory = spy.factory
        var noFile = Self.file, noHost = Self.turso
        noFile.service = .file(SQLiteFile(path: "notes.db"))
        noHost.hosts = []
        let wrong = Self.services.map { config in
            var config = config
            config.engine = .postgres
            return config
        }
        for config in wrong + [noFile, noHost] {
            guard case .connection(let message)? = try? await failure({ try await factory.openSession(for: config, purpose: purpose) }) else {
                Issue.record("\(config) was opened")
                continue
            }
            #expect(message.hasPrefix("The connection is not complete."))
        }
        #expect(spy.calls.isEmpty)
    }

    // MARK: Agents (D13)

    @Test func anAgentNeverGetsTheLoginOfTheUser() async throws {
        let spy = Spy(), factory = spy.factory, agent = SessionPurpose.agent(readOnly: true)
        let google = Authentication.google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: "agents@example.iam.gserviceaccount.com"))
        for (config, own) in [(Self.d1, AgentCredentials(password: "for-agents")), (Self.turso, AgentCredentials(password: "for-agents")), (Self.bigQuery, AgentCredentials(authentication: google))] {
            var config = config
            config.agentCredentials = own
            _ = try await failure { try await factory.openSession(for: config, purpose: agent) }
            let got = try #require(spy.calls.last).config
            #expect(got.password == own.password && got.authentication == own.authentication && got.agentCredentials == nil)
            _ = try await failure { try await factory.openSession(for: config, purpose: purpose) }
            let users = try #require(spy.calls.last).config
            #expect(users.password == config.password && users.authentication == config.authentication && users.agentCredentials == nil)
        }
        #expect(spy.calls.count == 6)
    }

    /// The rest could come from the user: the certificate of the connection, for example.
    @Test(arguments: [
        (d1, AgentCredentials()), (turso, AgentCredentials(username: "agent", password: "")), (bigQuery, AgentCredentials(password: "x")),
        (makeConfig(.mongodb, at: hidden), AgentCredentials(username: "agent")), (makeConfig(.postgres, at: hidden, password: "x"), AgentCredentials(password: "y")),
        (makeConfig(.mysql, at: hidden), AgentCredentials(authentication: .awsIAM(AWSIdentity()))), (makeConfig(.redis, at: hidden), AgentCredentials()),
    ])
    func aHalfLoginForAgentsIsRefused(config: ConnectionConfig, own: AgentCredentials) async throws {
        let spy = Spy()
        var config = config
        config.agentCredentials = own
        guard case .authentication(let message) = try await failure({ try await spy.factory.openSession(for: config, purpose: .agent(readOnly: true)) }) else { return #expect(Bool(false)) }
        #expect(message.contains("it is not complete") && spy.calls.isEmpty)
    }

    @Test func aFileHasNoLogin() async throws {
        let spy = Spy()
        var config = Self.file
        config.agentCredentials = AgentCredentials()
        #expect(try await failure { try await spy.factory.openSession(for: config, purpose: .agent(readOnly: true)) } == Spy.answer)
    }

    // MARK: The whole way

    @Test func aFileIsReadAndTheServerGuaranteesIt() async throws {
        let path = temporaryFolder.appending(path: "drivers-\(UUID().uuidString).db").path(percentEncoded: false)
        defer { for end in ["", "-wal", "-shm", "-journal"] { unlink(path + end) } }
        let config = ConnectionConfig(name: "Notes", engine: .sqlite, service: .file(SQLiteFile(path: path)))
        // It never makes one.
        guard case .file = try await failure({ try await SessionFactory().openSession(for: config, purpose: purpose) }) else { return #expect(Bool(false)) }
        #expect(!FileManager.default.fileExists(atPath: path))

        var owner: OpaquePointer?
        try #require(sqlite3_open(path, &owner) == SQLITE_OK && sqlite3_exec(owner, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT); INSERT INTO notes VALUES (1, 'hi')", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(owner)
        let writer = try await SessionFactory().openSession(for: config, purpose: .interactive(readOnly: false))
        _ = try await writer.execute("INSERT INTO notes VALUES (2, 'there')", options: ExecuteOptions())
        let other = try FileDescriptor.open(FilePath(path), .readOnly)
        #expect(SessionFactory.isOpenDatabase(other))
        await writer.close()
        #expect(!SessionFactory.isOpenDatabase(other))
        try other.close()

        let session = try await SessionFactory().openSession(for: config, purpose: .agent(readOnly: true))
        #expect(await session.readOnlyGuarantee.isByServer)
        #expect(try await session.value(of: "SELECT group_concat(body, ' ') FROM notes") == "hi there")
        _ = try await failure { try await session.execute("DELETE FROM notes", options: ExecuteOptions()) }
        #expect(try await session.value(of: "SELECT count(*) FROM notes") == "2")
        await session.close()
        #expect(await !session.isAlive)

        let visit = try await Visit(config, as: .agent(readOnly: true))
        #expect(visit.server.product == "SQLite" && visit.guarantee.isByServer)

        // APR-8: what was approved is for this file, and not for another one that has its name later.
        let marked = try await SessionFactory().marked(config)
        #expect(marked != config && marked.withoutFileMark == config)
        await (try await SessionFactory().openSession(for: marked, purpose: .agent(readOnly: true))).close()
        try FileManager.default.copyItem(atPath: path, toPath: path + "-other")
        #expect(rename(path + "-other", path) == 0)
        #expect(try await failure { try await SessionFactory().openSession(for: marked, purpose: .agent(readOnly: true)) }
            == .file("Another file took the place of the database since this was approved. Nothing was read or changed."))
        await (try await SessionFactory().openSession(for: config, purpose: .agent(readOnly: true))).close()
        unlink(path)
        guard case .file = try await failure({ try await SessionFactory().marked(config) }) else { return #expect(Bool(false)) }
        #expect(try await SessionFactory().marked(Self.d1) == Self.d1)
    }

    @Test func aServerOfLibSQLGetsTheTokenOfWhoeverAsks() async throws {
        let server = try await FakeLibSQL()
        var config = ConnectionConfig(name: "Bookings", engine: .sqlite, hosts: [server.listener.endpoint], password: FakeLibSQL.full, tls: TLSConfig(mode: .disable), service: .libSQL)
        config.agentCredentials = AgentCredentials(password: FakeLibSQL.reader)
        let factory = SessionFactory(connectTimeout: .seconds(10)), mine = try await Visit(config, as: .interactive(readOnly: true), with: factory)
        #expect(mine.server == ServerInfo(product: "libSQL", version: "0.24.33") && !mine.guarantee.isByServer)
        #expect(server.tokens.allSatisfy { $0 == FakeLibSQL.full || $0 == nil } && server.tokens.contains(FakeLibSQL.full))

        let before = server.tokens.count
        #expect(try await Visit(config, as: .agent(readOnly: true), with: factory).guarantee.isByServer)
        #expect(server.tokens.dropFirst(before).allSatisfy { $0 == FakeLibSQL.reader || $0 == nil })

        // Theirs is wrong, and they do not get the one of the user.
        config.agentCredentials?.password = "wr0ng-s3cret"
        let error = try await failure { try await Visit(config, as: .agent(readOnly: true), with: factory) }
        guard case .authentication = error else { return #expect(error == .authentication("")) }
        #expect(!String(reflecting: error).contains("s3cret") && server.tokens.last == "wr0ng-s3cret")
    }
}
