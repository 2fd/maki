import DBCore
@testable import DBStore
import Foundation
import Security
import Synchronization
import Testing

@Suite struct ConnectionVaultTests {
    private let backend = ScriptedVaultBackend()

    @Test func startsEmptyWithoutWriting() async throws {
        let vault = ConnectionVault(backend: backend)
        #expect(try await vault.connections().isEmpty)
        #expect(try await vault.setting("policy") == nil)
        #expect(backend.saves == 0)
    }

    @Test func settingsAndConnectionsLiveTogether() async throws {
        let backend = InMemoryVaultBackend()
        let vault = ConnectionVault(backend: backend), connection = makeConnection(alias: "shop")
        try await vault.change { $0.connections = [connection] }
        try await vault.setSetting(Data([1, 2]), for: "policy")
        try await vault.setSetting(Data([3]), for: "other")
        try await vault.setSetting(nil, for: "other")

        let reopened = ConnectionVault(backend: backend)
        #expect(try await reopened.connections() == [connection])
        #expect(try await reopened.setting("policy") == Data([1, 2]))
        #expect(try await reopened.setting("other") == nil)
    }

    @Test(arguments: [VaultError.accessDenied, .unavailable("locked")])
    func neverOverwritesWhatItCannotRead(_ error: VaultError) async throws {
        try await ConnectionVault(backend: backend).setSetting(Data([1]), for: "policy")
        let vault = ConnectionVault(backend: backend)
        let stored = backend.data, saves = backend.saves
        backend.failLoading(with: error)
        await #expect(throws: error) { try await vault.connections() }
        await #expect(throws: error) { try await vault.setSetting(Data([2]), for: "policy") }
        #expect(backend.data == stored && backend.saves == saves)
        backend.failLoading(with: nil)
        #expect(try await vault.setting("policy") == Data([1]))
    }

    @Test(arguments: [
        (#"{"version":4,"connections":[],"settings":{},"new":true}"#, VaultError.unsupportedVersion(4)),
        (#"{"version":0,"connections":[],"settings":{}}"#, .corrupted),
        (#"{"version":1,"connections":[{"name":"half"}],"settings":{}}"#, .corrupted),
        (#"{"connections":[]}"#, .corrupted),
        ("not json", .corrupted),
        ("", .corrupted),
    ])
    func refusesAPayloadItDoesNotUnderstand(_ payload: String, _ expected: VaultError) async throws {
        backend.set(data: Data(payload.utf8))
        let vault = ConnectionVault(backend: backend)
        await #expect(throws: expected) { try await vault.connections() }
        await #expect(throws: expected) { try await vault.setSetting(Data(), for: "policy") }
        #expect(backend.data == Data(payload.utf8) && backend.saves == 0)
    }

    @Test func refusesAConnectionWithoutHosts() async throws {
        try await ConnectionVault(backend: backend).change { $0.connections = [makeConnection(alias: "shop")] }
        let stored = String(decoding: try #require(backend.data), as: UTF8.self)
        let broken = stored.replacing(#"[{"host":"db.example.com","port":5432}]"#, with: "[]")
        try #require(broken != stored)
        backend.set(data: Data(broken.utf8))
        await #expect(throws: VaultError.corrupted) { try await ConnectionVault(backend: backend).connections() }
    }

    @Test func readsTheKeychainOncePerLaunch() async throws {
        try await ConnectionVault(backend: backend).change { $0.connections = [makeConnection(alias: "shop")] }
        let loads = backend.loads
        let vault = ConnectionVault(backend: backend)
        for _ in 0..<5 { #expect(try await vault.connections().map(\.alias) == ["shop"]) }
        try await vault.setSetting(Data([1]), for: "policy")
        #expect(try await vault.setting("policy") == Data([1]))
        #expect(backend.loads == loads + 1)
    }

    @Test func aFailedSaveDoesNotChangeWhatIsInMemory() async throws {
        let vault = ConnectionVault(backend: backend)
        try await vault.setSetting(Data([1]), for: "policy")
        backend.failSaving(with: VaultError.accessDenied)
        await #expect(throws: VaultError.accessDenied) { try await vault.setSetting(Data([2]), for: "policy") }
        #expect(try await vault.setting("policy") == Data([1]))
    }

    @Test func errorsOfTheBackendCarryNoCredentials() async throws {
        let vault = ConnectionVault(backend: backend)
        backend.failSaving(with: CocoaError(.fileWriteNoPermission))
        do {
            _ = try await vault.change { $0.connections = [makeConnection(alias: "shop")] }
            Issue.record("the save should fail")
        } catch {
            #expect(!"\(error) \(error.localizedDescription)".contains("hunter2"))
        }
    }
}

@Suite struct KeychainVaultBackendTests {
    /// Answers with fixed statuses and records the calls.
    private final class Keychain: Sendable {
        let calls = Mutex<[String]>([])
        let added = Mutex<[String: String]>([:])
        func backend(copy: OSStatus = errSecSuccess, result: Data? = nil, update: OSStatus = errSecSuccess, add: OSStatus = errSecSuccess) -> KeychainVaultBackend {
            KeychainVaultBackend(service: "test.service", client: .init(
                copyMatching: { _ in self.calls.withLock { $0.append("copy") }; return (copy, result) },
                update: { _, _ in self.calls.withLock { $0.append("update") }; return update },
                add: { item in
                    self.calls.withLock { $0.append("add") }
                    self.added.withLock { added in for (key, value) in item { added[key as String] = "\(value)" } }
                    return add
                }))
        }
    }
    private let keychain = Keychain()

    @Test func onlyAMissingItemReadsAsEmpty() throws {
        #expect(try keychain.backend(copy: errSecItemNotFound).load() == nil)
        #expect(try keychain.backend(result: Data([7])).load() == Data([7]))
        #expect(throws: VaultError.corrupted) { try keychain.backend(result: nil).load() }
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed])
    func aRefusalIsAnError(_ status: OSStatus) {
        #expect(throws: VaultError.accessDenied) { try keychain.backend(copy: status).load() }
        #expect(throws: VaultError.accessDenied) { try keychain.backend(update: status).save(Data()) }
        #expect(keychain.calls.withLock { $0 } == ["copy", "update"])
    }

    @Test func otherFailuresKeepTheirReason() throws {
        let error = #expect(throws: VaultError.self) { try keychain.backend(copy: errSecNotAvailable).load() }
        #expect(error != .accessDenied && error?.localizedDescription.contains("\(errSecNotAvailable)") == true)
    }

    @Test func createsTheItemOnlyWhenThereIsNone() throws {
        try keychain.backend().save(Data([1]))
        #expect(keychain.calls.withLock { $0 } == ["update"])
        try keychain.backend(update: errSecItemNotFound).save(Data([1]))
        #expect(keychain.calls.withLock { $0 } == ["update", "update", "add"])
        let item = keychain.added.withLock { $0 }
        #expect(item[kSecAttrService as String] == "test.service")
        #expect(item[kSecAttrAccessible as String] == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        #expect(item[kSecAttrSynchronizable as String] == "false")
        #expect(throws: VaultError.self) { try keychain.backend(update: errSecItemNotFound, add: errSecDuplicateItem).save(Data()) }
    }
}

/// SVC-4: what an older version can read is not changed, and what it cannot read says so.
@Suite struct VaultVersionTests {
    /// As version 0.1.0 of the app wrote it, byte by byte.
    private static let first = #"""
        {"connections":[{"agentAccess":"readOnly","alias":"shop","color":"gray","database":"shop","engine":"postgres","environment":"production","hosts":[{"host":"db.example.com","port":5432}],"id":"5B0C1E52-8D0B-4B0E-9C0B-3F1D5B7C9A11","name":"Shop","options":{"application_name":"shop"},"password":"hunter2","safeMode":"off","ssh":{"host":"bastion"},"tls":{"caCertificatePath":"\/ca.pem","mode":"verify-full"},"username":"ada","usesSRV":false}],"settings":{"policy":"AQI="},"version":1}
        """#

    private static let services: [ConnectionService] = [
        .file(SQLiteFile(path: "/a.db")), .d1(D1Database(accountID: "a", databaseID: "b")), .bigQuery(BigQueryProject(project: "example-project")),
    ]

    private func version(_ backend: InMemoryVaultBackend) throws -> Int {
        struct Header: Decodable { var version: Int }
        return try JSONDecoder().decode(Header.self, from: try #require(backend.load())).version
    }

    @Test func readsAVaultOfTheFirstVersionAndWritesTheSameBytes() async throws {
        let backend = InMemoryVaultBackend(data: Data(Self.first.utf8)), vault = ConnectionVault(backend: backend)
        let connection = try #require(try await vault.connections().first)
        #expect(connection == ConnectionConfig(
            id: try #require(UUID(uuidString: "5B0C1E52-8D0B-4B0E-9C0B-3F1D5B7C9A11")), name: "Shop", engine: .postgres, hosts: [HostPort(host: "db.example.com", port: 5432)],
            username: "ada", password: "hunter2", database: "shop", tls: TLSConfig(mode: .verifyFull, caCertificatePath: "/ca.pem"), ssh: SSHConfig(host: "bastion"),
            options: ["application_name": "shop"], environment: .production, alias: "shop"))
        try await vault.setSetting(Data([3]), for: "policy")
        try await vault.setSetting(Data([1, 2]), for: "policy")
        #expect(backend.load().map { String(decoding: $0, as: UTF8.self) } == Self.first)
    }

    @Test func aNewServiceRaisesTheVersionUntilItIsDeleted() async throws {
        for service in Self.services {
            let backend = InMemoryVaultBackend(), vault = ConnectionVault(backend: backend), old = makeConnection(alias: "shop")
            let new = ConnectionConfig(name: "New", engine: service.engine, alias: "new", service: service)
            try await vault.change { $0.connections = [old] }
            #expect(try version(backend) == 1)
            try await vault.change { $0.connections.append(new) }
            #expect(try version(backend) == 2)
            #expect(try await ConnectionVault(backend: backend).connections() == [old, new])
            try await vault.change { $0.connections.removeLast() }
            #expect(try version(backend) == 1)
        }
    }

    /// An older version would read these connections, and lose the new fields when it saves.
    /// It is of one request: a connection that keeps it would refuse its own file after a migration.
    @Test func theMarkOfAFileIsNotKept() async throws {
        let backend = InMemoryVaultBackend(), vault = ConnectionVault(backend: backend)
        let config = ConnectionConfig(name: "Notes", engine: .sqlite, service: .file(SQLiteFile(path: "/notes.db", isReadOnly: true, mark: "16-900")))
        try await vault.change { $0.connections = [config] }
        #expect(try await ConnectionVault(backend: backend).connections().map(\.service) == [.file(SQLiteFile(path: "/notes.db", isReadOnly: true))])
    }

    @Test func aNewFieldRaisesTheVersion() async throws {
        let changes: [@Sendable (inout ConnectionConfig) -> Void] = [
            { $0.authentication = .awsIAM(AWSIdentity()) }, { $0.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret") },
            { $0.limits = QueryLimits(bytesPerQuery: 1) }, { $0.tls.clientIdentity = ClientIdentity(format: .pkcs12, certificate: Data([1])) },
        ]
        for change in changes {
            let backend = InMemoryVaultBackend(), vault = ConnectionVault(backend: backend)
            var connection = makeConnection(alias: "shop")
            change(&connection)
            let changed = connection
            try await vault.change { $0.connections = [changed] }
            #expect(try version(backend) == 2)
            #expect(try await ConnectionVault(backend: backend).connections() == [changed])
        }
    }

    /// Older versions know three kinds of access. With another one they say that a newer app wrote the vault.
    @Test func onlyAMatrixThatTheyCannotReadNeedsTheNewestVersion() async throws {
        for (access, expected) in [(AgentAccess.off, 1), (.readOnly, 1), (.readWrite, 1), (AgentAccess(read: .allow), 3), (AgentAccess(read: .ask, update: .ask), 3)] {
            let backend = InMemoryVaultBackend()
            var shop = makeConnection(alias: "shop")
            shop.agentAccess = access
            try await ConnectionVault(backend: backend).change { [shop] in $0.connections = [shop] }
            #expect(try version(backend) == expected, "\(access.summary)")
            #expect(try await ConnectionVault(backend: backend).connections() == [shop])
        }
    }

    /// MODE-8, also for what another version saved.
    @Test func agentsNeverChangeWhatTheUserCannot() async throws {
        let backend = InMemoryVaultBackend()
        var shop = makeConnection(alias: "shop")
        shop.agentAccess = AgentAccess(read: .allow, update: .allow, delete: .ask)
        try await ConnectionVault(backend: backend).change { [shop] in $0.connections = [shop] }
        let stored = String(decoding: try #require(backend.load()), as: UTF8.self), older = stored.replacing(#""safeMode":"off""#, with: #""safeMode":"readOnly""#)
        try #require(older != stored)
        backend.save(Data(older.utf8))
        #expect(try await ConnectionVault(backend: backend).connections().map(\.agentAccess) == [AgentAccess(read: .allow)])
    }

    /// Whatever is added to the model later has to be in `needsNewerVault` too: this one looks at what is stored.
    @Test func everyKeyThatTheFirstVersionDidNotHaveRaisesTheVersion() async throws {
        let known: Set = ["id", "name", "engine", "hosts", "usesSRV", "username", "password", "database", "tls", "ssh", "options", "environment", "color", "group", "alias",
                          "agentAccess", "safeMode"]
        let connection = ConnectionConfig(name: "New", engine: .sqlite, hosts: [HostPort(host: "a", port: 1)], authentication: .awsIAM(AWSIdentity()), agentCredentials: AgentCredentials(),
                                          limits: QueryLimits(bytesPerQuery: 1))
        var full = connection
        full.service = .libSQL
        let keys = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(full)) as? [String: Any]).keys
        #expect(Set(keys).subtracting(known) == ["service", "authentication", "agentCredentials", "limits"])
        #expect(connection.needsNewerVault && full.needsNewerVault)
    }

    @Test func aBrokenServiceIsNotOpened() async throws {
        let backend = InMemoryVaultBackend()
        try await ConnectionVault(backend: backend).change {
            $0.connections = [ConnectionConfig(name: "x", engine: .sqlite, alias: "x", service: .file(SQLiteFile(path: "/a.db")))]
        }
        let stored = String(decoding: try #require(backend.load()), as: UTF8.self), broken = stored.replacing(#""engine":"sqlite""#, with: #""engine":"mysql""#)
        try #require(broken != stored)
        await #expect(throws: VaultError.corrupted) { try await ConnectionVault(backend: InMemoryVaultBackend(data: Data(broken.utf8))).connections() }
    }
}
