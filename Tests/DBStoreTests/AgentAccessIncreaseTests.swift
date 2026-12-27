import DBCore
import DBStore
import Foundation
import Testing

/// What the user has to confirm besides the access: a higher limit of data (BQ-3), and another login of agents (D13).
@MainActor @Suite struct AgentAccessIncreaseTests {
    private static let gibibyte = QueryLimits.defaultBytesPerQuery
    private let backend = ScriptedVaultBackend()

    @MainActor private final class Authorizer {
        var allows: Bool
        var requests: [AgentAccessIncrease] = []
        init(allows: Bool = false) { self.allows = allows }
        func authorize(_ increase: AgentAccessIncrease) async -> Bool {
            requests.append(increase)
            return allows
        }
    }

    private func repository(_ authorizer: Authorizer, _ vault: ConnectionVault? = nil) -> ConnectionRepository {
        ConnectionRepository(vault: vault ?? ConnectionVault(backend: backend), authorizer: authorizer.authorize)
    }
    private func stored() async throws -> [ConnectionConfig] { try await ConnectionVault(backend: backend).connections() }

    private func warehouse(limit: Int64? = nil) -> ConnectionConfig {
        ConnectionConfig(name: "Warehouse", engine: .bigquery, service: .bigQuery(BigQueryProject(project: "acme")), limits: limit.map { QueryLimits(bytesPerQuery: $0) })
    }

    // MARK: Approval for a while (APR-9)

    /// A connection without a time of its own has the one of the settings, so leaving its own can be more or less than before.
    @Test func theDefaultCountsAsTheOldAndTheNewTime() async throws {
        let authorizer = Authorizer(allows: true)
        let repository = ConnectionRepository(vault: ConnectionVault(backend: backend), standardDuration: { .minutes30 }, authorizer: authorizer.authorize)
        var saved = try await repository.add(makeConnection())
        #expect(authorizer.requests.isEmpty && saved.approvalDuration == nil)
        for (duration, suggested) in [(.once, nil), (nil, .minutes30), (.minutes30, nil), (.minutes15, nil), (nil, .minutes30), (.hour1, .hour1), (nil, nil)] as [(ApprovalDuration?, ApprovalDuration?)] {
            authorizer.requests = []
            saved.approvalDuration = duration
            saved = try await repository.update(saved)
            #expect(authorizer.requests.map(\.duration) == [suggested].compactMap(\.self) && saved.approvalDuration == duration)
        }
        // A copy is a new connection, unless the original asks for less.
        for (duration, copied) in [(.once, .once), (.untilQuit, nil), (nil, nil)] as [(ApprovalDuration?, ApprovalDuration?)] {
            saved.approvalDuration = duration
            saved = try await repository.update(saved)
            authorizer.requests = []
            #expect(try await repository.duplicate(saved.id).approvalDuration == copied && authorizer.requests.isEmpty)
        }
    }

    @Test func suggestingALongerTimeNeedsTheUser() async throws {
        let authorizer = Authorizer(), repository = repository(authorizer)
        var saved = try await repository.add(makeConnection())
        var raised = saved
        raised.approvalDuration = .hour1
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await repository.update(raised) }
        authorizer.allows = true
        saved = try await repository.update(raised)
        #expect(authorizer.requests.map(\.parts) == [[.duration], [.duration]] && saved.approvalDuration == .hour1)
        for (duration, asks) in [(ApprovalDuration.minutes15, false), (.once, false), (.untilQuit, true)] {
            let count = authorizer.requests.count
            saved.approvalDuration = duration
            saved = try await repository.update(saved)
            #expect(authorizer.requests.count == count + (asks ? 1 : 0), "\(duration)")
        }
        let count = authorizer.requests.count
        #expect(try await repository.duplicate(saved.id).approvalDuration == nil && authorizer.requests.count == count)
    }

    // MARK: Limit

    @Test func aHigherLimitNeedsTheUser() async throws {
        let authorizer = Authorizer(), repository = repository(authorizer)
        let saved = try await repository.add(warehouse())
        var raised = saved
        raised.limits = QueryLimits(bytesPerQuery: Self.gibibyte + 1)
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await repository.update(raised) }
        #expect(try await stored() == [saved])
        authorizer.allows = true
        #expect(try await repository.update(raised) == raised)
        #expect(authorizer.requests.map(\.parts) == [[.byteLimit], [.byteLimit]])
        #expect(authorizer.requests.last?.connection == raised)
    }

    /// Less than before, the usual limit written down, and a limit that nobody uses.
    @Test func otherLimitsAskNothing() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        var saved = try await repository.add(warehouse(limit: 5 * Self.gibibyte))
        #expect(authorizer.requests.map(\.parts) == [[.byteLimit]])
        for limit in [3 * Self.gibibyte, Self.gibibyte, nil, Self.gibibyte, 0] {
            saved.limits = limit.map { QueryLimits(bytesPerQuery: $0) }
            try await repository.update(saved)
        }
        var server = makeConnection()
        server.limits = QueryLimits(bytesPerQuery: 900 * Self.gibibyte)
        server = try await repository.add(server)
        #expect(authorizer.requests.count == 1)

        // Then it starts to be in use.
        (server.engine, server.service, server.hosts) = (.bigquery, .bigQuery(BigQueryProject(project: "acme")), [])
        try await repository.update(server)
        #expect(authorizer.requests.last?.parts == [.byteLimit])
        #expect(authorizer.requests.count == 2)
    }

    @Test func aNewConnectionWithAHighLimitNeedsTheUser() async throws {
        let authorizer = Authorizer(), repository = repository(authorizer)
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await repository.add(warehouse(limit: 2 * Self.gibibyte)) }
        #expect(try await stored().isEmpty)
    }

    @Test func aDuplicateHasTheUsualLimit() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        let high = try await repository.add(warehouse(limit: 2 * Self.gibibyte)), low = try await repository.add(warehouse(limit: 1_000))
        #expect(try await repository.duplicate(high.id).maximumBytesPerQuery == Self.gibibyte)
        #expect(try await repository.duplicate(low.id).maximumBytesPerQuery == 1_000)
        #expect(authorizer.requests.count == 1)
    }

    @Test func aLimitLoweredElsewhereIsNotRaisedByAStaleCopy() async throws {
        let authorizer = Authorizer(allows: true), vault = ConnectionVault(backend: backend)
        let stale = repository(authorizer, vault), other = repository(Authorizer(), vault)
        var saved = try await stale.add(warehouse(limit: 4 * Self.gibibyte))
        await other.load()
        var lowered = saved
        lowered.limits = nil
        try await other.update(lowered)
        saved.name = "Renamed"
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await stale.update(saved) }
        #expect(authorizer.requests.count == 1)
        #expect(try await stored() == [lowered])
    }

    // MARK: Login of agents

    @Test(arguments: [nil, AgentCredentials(username: "agent", password: "other"), AgentCredentials(username: "root", password: "agent-secret")])
    func anotherLoginOfAgentsNeedsTheUser(_ new: AgentCredentials?) async throws {
        let authorizer = Authorizer(), repository = repository(authorizer)
        var shop = makeConnection()
        shop.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        shop = try await repository.add(shop)
        #expect(authorizer.requests.isEmpty)
        var changed = shop
        changed.agentCredentials = new
        await #expect(throws: ConnectionRepositoryError.accessNotAuthorized) { try await repository.update(changed) }
        #expect(try await stored() == [shop])
        authorizer.allows = true
        try await repository.update(changed)
        #expect(authorizer.requests.map(\.parts) == [[.login], [.login]])
        #expect(!"\(authorizer.requests)".contains("agent-secret"))
    }

    @Test func aLoginOfTheirOwnForTheFirstTimeAsksNothing() async throws {
        let authorizer = Authorizer(), repository = repository(authorizer)
        var shop = try await repository.add(makeConnection())
        shop.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        try await repository.update(shop)
        #expect(authorizer.requests.isEmpty)
    }

    /// One question for all of it.
    @Test func everythingThatChangesIsInOneQuestion() async throws {
        let authorizer = Authorizer(allows: true), repository = repository(authorizer)
        var saved = warehouse()
        saved.agentCredentials = AgentCredentials(authentication: .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: "agent@acme.iam.gserviceaccount.com")))
        saved = try await repository.add(saved)
        (saved.agentCredentials, saved.agentAccess, saved.limits, saved.approvalDuration) = (nil, .readWrite, QueryLimits(bytesPerQuery: 9 * Self.gibibyte), .hour1)
        try await repository.update(saved)
        #expect(authorizer.requests.map(\.parts) == [Set(AgentAccessIncrease.Part.allCases)])
        #expect(authorizer.requests.first?.current == .readOnly)
    }
}
