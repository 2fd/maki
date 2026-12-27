import DBCore
import Foundation
import Observation

public enum ConnectionRepositoryError: Error, Sendable, Hashable {
    case notFound
    case alreadyExists
    /// The text says what to change, in words for the user.
    case invalidAlias(String)
    /// Something is missing, and nothing can be saved without it.
    case incomplete(ConnectionProblem)
    /// The user did not confirm what `AgentAccessIncrease` says (SEC-2, BQ-3).
    case accessNotAuthorized
}

extension ConnectionRepositoryError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: "This connection no longer exists."
        case .alreadyExists: "This connection was already added."
        case .invalidAlias(let problem): problem
        case .incomplete(let problem): problem.localizedDescription
        case .accessNotAuthorized: "Nothing was saved, because the change was not confirmed."
        }
    }
}

/// Asks the user to confirm with biometrics. Anything but `true` refuses the change.
public typealias AgentAccessAuthorizer = @MainActor @Sendable (AgentAccessIncrease) async -> Bool

/// The user's connections, for the UI. Every change is saved to the vault before it shows in `all`.
@MainActor @Observable
public final class ConnectionRepository {
    public enum LoadState: Sendable, Hashable {
        case idle, loading, loaded
        /// Nothing can be added or changed until a `load()` succeeds.
        case failed(VaultError)
    }

    public private(set) var all: [ConnectionConfig] = []
    public private(set) var state = LoadState.idle

    @ObservationIgnored private let vault: ConnectionVault
    @ObservationIgnored private let authorize: AgentAccessAuthorizer
    @ObservationIgnored private var revision = 0
    /// What the approval window suggests for a connection that does not say it (APR-9).
    @ObservationIgnored public let standardDuration: @MainActor () -> ApprovalDuration

    public init(vault: ConnectionVault, standardDuration: @escaping @MainActor () -> ApprovalDuration = { .once }, authorizer: @escaping AgentAccessAuthorizer) {
        self.vault = vault
        self.standardDuration = standardDuration
        authorize = authorizer
    }

    /// Group names in use, sorted.
    public var groups: [String] { Set(all.compactMap(\.group)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    public func connection(_ id: ConnectionConfig.ID) -> ConnectionConfig? { all.first { $0.id == id } }

    /// Reads the vault again. The outcome is in `state`; a failure keeps the connections already shown.
    public func load() async {
        state = .loading
        do { apply(try await vault.snapshot()) } catch { state = .failed(Self.vaultError(error)) }
    }

    /// An empty alias is replaced by one made from the name.
    @discardableResult
    public func add(_ config: ConnectionConfig) async throws -> ConnectionConfig {
        try await loadIfNeeded()
        guard connection(config.id) == nil else { throw ConnectionRepositoryError.alreadyExists }
        let config = config.withAgentsLimited
        _ = try Self.prepared(config, among: all)
        let standard = standardDuration(), confirmed = try await confirmIncrease(to: config, from: nil, standard: standard)
        return try await save(config) { stored, contents in
            guard !contents.connections.contains(where: { $0.id == stored.id }) else { throw ConnectionRepositoryError.alreadyExists }
            guard AgentAccessIncrease.parts(from: nil, to: stored, standard: standard).isSubset(of: confirmed) else { throw ConnectionRepositoryError.accessNotAuthorized }
            contents.connections.append(stored)
        }
    }

    /// Replaces the connection with the same id. What `AgentAccessIncrease` says asks the user first; if refused, nothing is saved.
    /// Changing the server keeps the access: it is the user who points the connection elsewhere.
    @discardableResult
    public func update(_ config: ConnectionConfig) async throws -> ConnectionConfig {
        try await loadIfNeeded()
        guard let current = connection(config.id) else { throw ConnectionRepositoryError.notFound }
        let config = config.withAgentsLimited
        _ = try Self.prepared(config, among: all)
        let standard = standardDuration(), confirmed = try await confirmIncrease(to: config, from: current, standard: standard)
        return try await save(config) { stored, contents in
            guard let index = contents.connections.firstIndex(where: { $0.id == stored.id }) else { throw ConnectionRepositoryError.notFound }
            // The access or the limit may have been lowered after `current` was read. Only what the user confirmed can raise them.
            guard AgentAccessIncrease.parts(from: contents.connections[index], to: stored, standard: standard).isSubset(of: confirmed) else {
                throw ConnectionRepositoryError.accessNotAuthorized
            }
            contents.connections[index] = stored
        }
    }

    public func delete(_ id: ConnectionConfig.ID) async throws {
        try await loadIfNeeded()
        try await commit { contents in
            guard contents.connections.contains(where: { $0.id == id }) else { throw ConnectionRepositoryError.notFound }
            contents.connections.removeAll { $0.id == id }
        }
    }

    /// The copy is a new connection, so agents can only read, and only after asking (D3), and for no longer (APR-9) nor for more data (BQ-3) than usual.
    @discardableResult
    public func duplicate(_ id: ConnectionConfig.ID) async throws -> ConnectionConfig {
        try await loadIfNeeded()
        guard var copy = connection(id) else { throw ConnectionRepositoryError.notFound }
        copy.id = UUID()
        copy.name += " copy"
        copy.alias = ConnectionAlias.unique(copy.alias, among: all.map(\.alias))
        copy.agentAccess = copy.agentAccess.limited(to: .readOnly)
        if let duration = copy.approvalDuration, duration > standardDuration() { copy.approvalDuration = nil }
        if copy.maximumBytesPerQuery > QueryLimits.defaultBytesPerQuery { copy.limits = nil }
        return try await add(copy)
    }

    /// `nil` or a blank name takes the connections out of their group.
    public func move(_ ids: Set<ConnectionConfig.ID>, toGroup group: String?) async throws {
        try await loadIfNeeded()
        let group = Self.normalized(group)
        try await commit { contents in
            for index in contents.connections.indices where ids.contains(contents.connections[index].id) {
                contents.connections[index].group = group
            }
        }
    }

    /// Puts these connections in this order, in the places that they have now among the others.
    public func reorder(_ ids: [ConnectionConfig.ID]) async throws {
        try await loadIfNeeded()
        try await commit { contents in
            let positions = Dictionary(ids.enumerated().map { ($1, $0) }) { first, _ in first }
            let places = contents.connections.indices.filter { positions[contents.connections[$0].id] != nil }
            let ordered = places.map { contents.connections[$0] }.sorted { positions[$0.id, default: 0] < positions[$1.id, default: 0] }
            for (place, connection) in zip(places, ordered) { contents.connections[place] = connection }
        }
    }

    // MARK: -

    /// Returns what the user confirmed. Throws when the user refuses it.
    private func confirmIncrease(to config: ConnectionConfig, from current: ConnectionConfig?, standard: ApprovalDuration) async throws -> Set<AgentAccessIncrease.Part> {
        let increase = AgentAccessIncrease(from: current, to: config, standard: standard)
        guard !increase.parts.isEmpty else { return [] }
        guard await authorize(increase) else { throw ConnectionRepositoryError.accessNotAuthorized }
        return increase.parts
    }

    private func save(_ config: ConnectionConfig,
                      _ body: @escaping @Sendable (ConnectionConfig, inout ConnectionVault.Contents) throws -> Void) async throws -> ConnectionConfig {
        // Checked against what is stored, which may not be what is on screen.
        try await commit { contents in try body(try Self.prepared(config, among: contents.connections), &contents) }
        // Gone only if another change deleted it right after it was saved.
        guard let saved = connection(config.id) else { throw ConnectionRepositoryError.notFound }
        return saved
    }

    /// The connection as it will be stored, or the reason why it cannot be.
    private nonisolated static func prepared(_ config: ConnectionConfig, among connections: [ConnectionConfig]) throws -> ConnectionConfig {
        if let problem = config.problem { throw ConnectionRepositoryError.incomplete(problem) }
        var config = config.withAgentsLimited
        config.group = normalized(config.group)
        let aliases = connections.filter { $0.id != config.id }.map(\.alias)
        if config.alias.isEmpty { config.alias = ConnectionAlias.unique(ConnectionAlias.slugify(config.name), among: aliases) }
        if let problem = ConnectionAlias.problem(with: config.alias, among: aliases) { throw ConnectionRepositoryError.invalidAlias(problem) }
        return config
    }

    private func commit(_ body: @escaping @Sendable (inout ConnectionVault.Contents) throws -> Void) async throws {
        apply(try await vault.change(body))
    }

    private func loadIfNeeded() async throws {
        if state != .loaded { await load() }
        if case .failed(let error) = state { throw error }
    }

    private func apply(_ snapshot: ConnectionVault.Snapshot) {
        // Results can arrive out of order when several changes overlap.
        if snapshot.revision > revision {
            revision = snapshot.revision
            all = snapshot.connections
        }
        state = .loaded
    }

    private nonisolated static func normalized(_ group: String?) -> String? {
        let name = group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    private static func vaultError(_ error: any Error) -> VaultError { error as? VaultError ?? .unavailable(error.localizedDescription) }
}
