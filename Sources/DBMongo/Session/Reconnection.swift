import DBCore
import DBLanguage
import DBNet

extension MongoDialer {
    private static let lookupTimeout = Duration.seconds(5)

    /// Whoever opened a tunnel is the only one who can reach another server.
    private var canChangeServer: Bool { config.ssh == nil }
    var canFollowPrimary: Bool { canChangeServer && !options.isDirect }

    /// Connects again, to the server that is the right one now: the primary of a replica set may be another one, and a cluster may have
    /// other servers.
    func reopen(after server: ServerDescription) async throws -> (MongoDialer, MongoConnection) {
        guard canChangeServer else { return (self, try await open()) }
        // Without an answer, or with one that `resolve` refuses, the servers that worked before are still the best guess.
        if let fresh = try? await lookUpAgain?(min(connectTimeout, Self.lookupTimeout)) {
            return try await reopen(with: fresh, among: fresh.hosts)
        }
        if Task.isCancelled { throw DBError.cancelled }
        // Otherwise only one server is possible, or nobody knows another with the same data.
        let hasOthers = server.replicaSet != nil || server.role == .router && config.hosts.count > 1
        guard !options.isDirect, !options.isLoadBalanced, hasOthers else { return (self, try await open()) }
        return try await reopen(with: config, among: [endpoint] + (config.usesSRV ? [] : config.hosts) + server.members)
    }

    private func reopen(with config: ConnectionConfig, among hosts: [HostPort]) async throws -> (MongoDialer, MongoConnection) {
        var known = config
        known.hosts = hosts
        let host = try await MongoTopology.selectServer(for: known, purpose: purpose, connectTimeout: connectTimeout)
        let dialer = try MongoDialer(config: config, purpose: purpose, endpoint: host, tlsServerName: host == endpoint ? tlsServerName : host.host,
                                     connectTimeout: connectTimeout, lookUpAgain: lookUpAgain)
        return (dialer, try await dialer.open())
    }
}
