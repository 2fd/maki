import DBCore
import DBStore
import Foundation
import Testing

@MainActor @Suite struct ConnectionRepositoryTests {
    private let backend = ScriptedVaultBackend()

    @MainActor private final class Authorizer {
        var allows: Bool
        var requests: [AgentAccessIncrease] = []
        /// Runs while the user is being asked.
        var meanwhile: () async throws -> Void = {}
        init(allows: Bool) { self.allows = allows }
        func authorize(_ increase: AgentAccessIncrease) async -> Bool {
            requests.append(increase)
            do { try await meanwhile() } catch { Issue.record(error) }
            return allows
        }
    }

    private func repository(_ authorizer: Authorizer = Authorizer(allows: false)) -> ConnectionRepository {
        ConnectionRepository(vault: ConnectionVault(backend: backend), authorizer: authorizer.authorize)
    }
    private func stored() async throws -> [ConnectionConfig] { try await ConnectionVault(backend: backend).connections() }

    @Test func loadsWhatWasSaved() async throws {
        let first = repository()
        #expect(first.state == .idle)
        let saved = try await first.add(makeConnection("Café del Mar"))
        #expect(saved.alias == "cafe-del-mar")
        let second = repository()
        await second.load()
        #expect(second.state == .loaded)
        #expect(second.all == [saved])
        #expect(second.connection(saved.id)?.password == "hunter2")
    }

    @Test func reportsAFailedLoadAndChangesNothing() async throws {
        try await repository().add(makeConnection())
        let before = backend.data
        backend.failLoading(with: VaultError.accessDenied)
        let repository = repository()
        await repository.load()
        #expect(repository.state == .failed(.accessDenied))
        await #expect(throws: VaultError.accessDenied) { try await repository.add(makeConnection("Other")) }
        #expect(backend.data == before)
        backend.failLoading(with: nil)
        await repository.load()
        #expect(repository.state == .loaded && repository.all.count == 1)
    }

    @Test func aFailedSaveDoesNotShow() async throws {
        let repository = repository()
        backend.failSaving(with: VaultError.unavailable("disk"))
        await #expect(throws: VaultError.unavailable("disk")) { try await repository.add(makeConnection()) }
        #expect(repository.all.isEmpty)
    }

    @Test func aliasesStayValidAndUnique() async throws {
        let repository = repository()
        let shop = try await repository.add(makeConnection("Shop"))
        let second = try await repository.add(makeConnection("Shop"))
        #expect(shop.alias == "shop" && second.alias != "shop" && !second.alias.isEmpty)
        for alias in ["shop", "Not valid", "--flag", String(repeating: "a", count: 500)] {
            await #expect(throws: ConnectionRepositoryError.self, "\(alias)") { try await repository.add(makeConnection("New", alias: alias)) }
            var changed = second
            changed.alias = alias
            await #expect(throws: ConnectionRepositoryError.self, "\(alias)") { try await repository.update(changed) }
        }
        #expect(repository.all == [shop, second])
        #expect(try await repository.update(shop) == shop)
    }

    @Test func overlappingAddsGetDifferentAliases() async throws {
        let repository = repository()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await repository.add(makeConnection("Shop")) } }
            try await group.waitForAll()
        }
        #expect(Set(repository.all.map(\.alias)).count == 8)
        #expect(try await stored() == repository.all)
    }

    @Test func rejectsWhatCannotBeSaved() async throws {
        let repository = repository()
        let shop = try await repository.add(makeConnection())
        await #expect(throws: ConnectionRepositoryError.alreadyExists) { try await repository.add(shop) }
        await #expect(throws: ConnectionRepositoryError.notFound) { try await repository.update(makeConnection("Ghost")) }
        await #expect(throws: ConnectionRepositoryError.notFound) { try await repository.delete(UUID()) }
        await #expect(throws: ConnectionRepositoryError.notFound) { try await repository.duplicate(UUID()) }
        var hostless = shop
        hostless.hosts = []
        await #expect(throws: ConnectionRepositoryError.incomplete(.missingHost)) { try await repository.update(hostless) }
        #expect(repository.all == [shop])
    }

    // MARK: SEC-2

    @Test(arguments: [(AgentAccess.off, AgentAccess.readOnly), (.off, .readWrite), (.readOnly, .readWrite)])
    func raisingAccessNeedsTheUser(_ from: AgentAccess, _ to: AgentAccess) async throws {
        let authorizer = Authorizer(allows: false), repository = repository(authorizer)
        let shop = try await repository.add(makeConnection(access: from))
        #expect(authorizer.requests.isEmpty)
        var raised = shop
        raised.agentAccess = to
        raised.name = "Renamed"
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await repository.update(raised) }
        #expect(repository.all == [shop])
        #expect(try await stored() == [shop])

        authorizer.allows = true
        #expect(try await repository.update(raised) == raised)
        #expect(authorizer.requests.map(\.current) == [from, from])
        #expect(authorizer.requests.last?.connection.agentAccess == to)
    }

    @Test func loweringAccessAndChangingTheServerAskNothing() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        var shop = try await repository.add(makeConnection(access: .readWrite))
        #expect(authorizer.requests.count == 1)
        shop.hosts = [HostPort(host: "other.example.com", port: 5433)]
        shop.database = "other"
        shop.engine = .mysql
        #expect(try await repository.update(shop).agentAccess == .readWrite)
        shop.agentAccess = .off
        try await repository.update(shop)
        #expect(authorizer.requests.count == 1)
    }

    @Test func reorderingMovesOnlyTheOnesItNames() async throws {
        let repository = repository()
        var ids: [String: UUID] = [:]
        for name in ["A", "x", "B", "y", "C"] { ids[name] = try await repository.add(makeConnection(name)).id }
        let order = try ["C", "A", "B"].map { try #require(ids[$0]) }
        // One that was deleted meanwhile, and one twice, change nothing.
        try await repository.reorder(order + [UUID(), order[0]])
        #expect(repository.all.map(\.name) == ["C", "x", "A", "y", "B"])
        #expect(try await stored() == repository.all)
    }

    @Test func aNewConnectionWithWriteAccessNeedsTheUser() async throws {
        let repository = repository()
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await repository.add(makeConnection(access: .readWrite)) }
        #expect(try await stored().isEmpty)
    }

    @Test func accessLoweredElsewhereIsNotRaisedByAStaleCopy() async throws {
        let authorizer = Authorizer(allows: true), vault = ConnectionVault(backend: backend)
        let stale = ConnectionRepository(vault: vault, authorizer: authorizer.authorize)
        let other = ConnectionRepository(vault: vault, authorizer: { _ in false })
        var shop = try await stale.add(makeConnection(access: .readOnly))
        await other.load()
        var lowered = shop
        lowered.agentAccess = .off
        try await other.update(lowered)
        shop.name = "Renamed"
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await stale.update(shop) }
        #expect(authorizer.requests.isEmpty)
        #expect(try await stored() == [lowered])
    }

    @Test func aConnectionDeletedWhileAskingStaysDeleted() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        var shop = try await repository.add(makeConnection())
        let id = shop.id
        authorizer.meanwhile = { try await repository.delete(id) }
        shop.agentAccess = .readWrite
        await #expect(throws: ConnectionRepositoryError.notFound) { try await repository.update(shop) }
        #expect(try await stored().isEmpty)
    }

    @Test func invalidChangesAreRejectedBeforeAskingTheUser() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        var shop = try await repository.add(makeConnection())
        shop.agentAccess = .readWrite
        shop.alias = "Not valid"
        await #expect(throws: ConnectionRepositoryError.self) { try await repository.update(shop) }
        #expect(authorizer.requests.isEmpty)
    }

    // MARK: Organising

    @Test func aDuplicateIsANewConnectionWithoutWriteAccess() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        let shop = try await repository.add(makeConnection(access: .readWrite, group: "Work"))
        let copy = try await repository.duplicate(shop.id)
        #expect(copy.id != shop.id && copy.alias != shop.alias && copy.name == "Shop copy")
        #expect(copy.agentAccess == .readOnly && copy.password == "hunter2" && copy.group == "Work")
        #expect(authorizer.requests.count == 1)
        let closed = try await repository.add(makeConnection("Closed", access: .off))
        #expect(try await repository.duplicate(closed.id).agentAccess == .off)
    }

    @Test func movesBetweenGroups() async throws {
        let repository = repository()
        let first = try await repository.add(makeConnection("A", group: "  Work "))
        let second = try await repository.add(makeConnection("B", group: " "))
        #expect(first.group == "Work" && second.group == nil)
        try await repository.move([second.id, UUID()], toGroup: "Home")
        #expect(repository.groups == ["Home", "Work"])
        try await repository.move([first.id, second.id], toGroup: "  ")
        #expect(repository.groups.isEmpty)
        #expect(try await stored() == repository.all)
    }

    @Test func deletesOnlyTheOneAskedFor() async throws {
        let repository = repository()
        let first = try await repository.add(makeConnection("A")), second = try await repository.add(makeConnection("B"))
        try await repository.delete(first.id)
        #expect(repository.all == [second])
        #expect(try await stored() == [second])
    }

    @Test func keepsTheSettingsOfOtherModules() async throws {
        let vault = ConnectionVault(backend: backend)
        try await vault.setSetting(Data([9]), for: "policy")
        try await repository().add(makeConnection())
        #expect(try await vault.setting("policy") == Data([9]))
    }

    @Test func descriptionsHideThePassword() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        try await repository.add(makeConnection(access: .readWrite))
        var dumped = ""
        dump(authorizer.requests, to: &dumped)
        #expect(!dumped.contains("hunter2") && !"\(authorizer.requests)".contains("hunter2"))
    }
}
