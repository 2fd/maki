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
        (#"{"version":2,"connections":[],"settings":{},"new":true}"#, VaultError.unsupportedVersion(2)),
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
