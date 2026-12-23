import DBCore
import DBNet
import Foundation

/// Finds which server to connect to. `DBDrivers` calls it before opening tunnels and sessions (CON-8).
///
/// For `mongodb+srv`: look up `srvRecordName` (SRV) and the host itself (TXT), pass both to `resolve`, then `selectServer`.
public enum MongoTopology {
    // MARK: Seed list from DNS
    // https://github.com/mongodb/specifications/blob/master/source/initial-dns-seedlist-discovery/initial-dns-seedlist-discovery.md

    /// Looks up the name of a connection again and gives what `resolve` says now. After maintenance or a change of size, Atlas can give a cluster
    /// other names (ATL-2). Nothing in the connection itself says that it came from a name: whoever wrote its text could then choose another one,
    /// and the login would go there.
    public typealias ServerLookup = @Sendable (_ limit: Duration) async throws -> ConnectionConfig

    /// `_mongodb._tcp.<host>`.
    public static func srvRecordName(for config: ConnectionConfig) -> String {
        let service = config.options.first { $0.key.lowercased() == "srvservicename" && !$0.value.isEmpty }?.value ?? "mongodb"
        return "_\(service)._tcp.\(normalized(config.primaryHost?.host ?? ""))"
    }

    /// Replaces the SRV name with the real hosts, and adds the options that DNS gives for `authSource`, `replicaSet` and `loadBalanced`.
    /// The ones of the connection win. A session that has to reconnect can do it again: see `ServerLookup`.
    public static func resolve(_ config: ConnectionConfig, srv: [SRVRecord], txt: [String]) throws(DBError) -> ConnectionConfig {
        let name = normalized(config.primaryHost?.host ?? "")
        guard !srv.isEmpty else { throw .connection("DNS has no MongoDB servers for “\(name)”.") }

        // Without this check, a DNS answer could send the credentials to another domain.
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        let domain = "." + (labels.count >= 3 ? labels.dropFirst().joined(separator: ".") : name)
        var result = config
        result.usesSRV = false
        result.hosts = []
        for record in srv {
            let host = normalized(record.target)
            guard host.hasSuffix(domain), host.utf8.count > domain.utf8.count, (1...65535).contains(record.port) else {
                throw .connection("DNS answered with the server “\(host)”, which does not belong to the domain of “\(name)”.")
            }
            let address = HostPort(host: host, port: record.port)
            if !result.hosts.contains(address) { result.hosts.append(address) }
        }

        guard txt.count <= 1 else { throw .connection("DNS has more than one set of options for “\(name)”.") }
        for pair in (txt.first ?? "").split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let value = parts[1].removingPercentEncoding, !value.isEmpty,
                  let option = ["authSource", "replicaSet", "loadBalanced"].first(where: { $0.lowercased() == parts[0].lowercased() }) else {
                throw .connection("DNS has options for “\(name)” that are not allowed there. Only authSource, replicaSet and loadBalanced are.")
            }
            guard !config.options.contains(where: { $0.key.lowercased() == option.lowercased() }) else { continue }
            result.options[option] = value
        }
        return result
    }

    private static func normalized(_ host: String) -> String {
        let host = host.lowercased()
        return host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    // MARK: Server selection

    /// Asks the hosts of the connection, and the ones they name, until one can serve this session: the primary, any router
    /// of a sharded cluster, or a standalone server. Read-only sessions follow `readPreference` and may get a secondary.
    /// With `directConnection=true` or `loadBalanced=true`, the only host is returned without asking.
    ///
    /// - Parameter reach: Where to connect for a server address, e.g. the local end of a tunnel. TLS uses the server address.
    /// - Returns: The server address, not the reachable one.
    public static func selectServer(
        for config: ConnectionConfig, purpose: SessionPurpose, connectTimeout: Duration,
        reach: @escaping @Sendable (HostPort) async throws -> HostPort = { $0 }
    ) async throws -> HostPort {
        let options = try MongoOptions(config)
        if options.isDirect || options.isLoadBalanced {
            guard config.hosts.count == 1, let host = config.primaryHost else { throw DBError.connection("directConnection=true needs exactly one host.") }
            return host
        }
        return try await withTimeout(connectTimeout, "The servers did not answer in time.") {
            try await ask(config, Selection(options: options, isReadOnly: purpose.isReadOnly), purpose, connectTimeout, reach)
        }
    }

    private static func ask(_ config: ConnectionConfig, _ initial: Selection, _ purpose: SessionPurpose, _ timeout: Duration,
                            _ reach: @escaping @Sendable (HostPort) async throws -> HostPort) async throws -> HostPort {
        var selection = initial
        // Leaves time for two rounds: the hosts of the connection and the ones that they name.
        let probeTimeout = timeout * 2 / 5
        return try await withThrowingTaskGroup(of: (HostPort, Result<ServerDescription, any Error>).self) { group in
            defer { group.cancelAll() }
            func probe(_ hosts: [HostPort]) {
                for host in hosts where selection.shouldAsk(host) {
                    group.addTask {
                        do {
                            let dialer = try MongoDialer(config: config, purpose: purpose, endpoint: try await reach(host),
                                                         tlsServerName: host.host, connectTimeout: probeTimeout)
                            return (host, .success(try await dialer.describeServer()))
                        } catch {
                            return (host, .failure(error))
                        }
                    }
                }
            }
            probe(config.hosts)
            while let (host, result) = try await group.next() {
                if Task.isCancelled { throw DBError.cancelled }
                switch result {
                case .success(let server):
                    if selection.accepts(host, server) { return host }
                    probe(server.members + (server.primary.map { [$0] } ?? []))
                case .failure(let error): selection.failures.append((host, error))
                }
            }
            return try selection.best()
        }
    }
}

/// The rules of https://github.com/mongodb/specifications/blob/master/source/server-selection/server-selection.md for a
/// single choice: among equals, the first server to answer is also the nearest one.
private struct Selection {
    private static let maximumServers = 50

    let options: MongoOptions
    let isReadOnly: Bool
    var failures: [(host: HostPort, error: any Error)] = []
    private var asked: Set<HostPort> = []
    /// The best server that is not good enough to stop asking, because another one may be better.
    private var fallback: (host: HostPort, rank: Int)?
    private var reportedPrimary: HostPort?
    private var foundSets: Set<String> = []

    init(options: MongoOptions, isReadOnly: Bool) {
        self.options = options
        self.isReadOnly = isReadOnly
    }

    mutating func shouldAsk(_ host: HostPort) -> Bool {
        asked.count < Self.maximumServers && asked.insert(HostPort(host: host.host.lowercased(), port: host.port)).inserted
    }

    /// True when there is no need to wait for other answers.
    mutating func accepts(_ host: HostPort, _ server: ServerDescription) -> Bool {
        if let expected = options.replicaSet, server.role != .router {
            guard server.replicaSet == expected else {
                failures.append((host, DBError.connection("\(host) belongs to "
                    + (server.replicaSet.map { "the replica set “\($0)”" } ?? "no replica set") + ", not to “\(expected)”.")))
                return false
            }
        }
        if let name = server.replicaSet { foundSets.insert(name) }
        reportedPrimary = server.primary ?? reportedPrimary

        let preference = options.readPreference, mode = isReadOnly ? preference.mode : .primary
        switch server.role {
        case .standalone, .router: return true
        case .other: return false
        case .primary:
            switch mode {
            case .primary, .primaryPreferred: return true
            case .nearest: return isBest(host, preference.rank(of: server.tags))
            case .secondaryPreferred: return isBest(host, .max)
            case .secondary: return false
            }
        case .secondary:
            switch mode {
            case .secondary, .secondaryPreferred, .nearest: return isBest(host, preference.rank(of: server.tags))
            case .primaryPreferred:
                // Even the best secondary has to wait for a primary.
                _ = isBest(host, preference.rank(of: server.tags))
                return false
            case .primary: return false
            }
        }
    }

    /// Remembers the server when it is better than the others. With rank 0, no other can be.
    private mutating func isBest(_ host: HostPort, _ rank: Int?) -> Bool {
        guard let rank else { return false }
        if rank < fallback?.rank ?? .max || fallback == nil { fallback = (host, rank) }
        return rank == 0
    }

    /// Once every server answered or failed.
    func best() throws -> HostPort {
        if let fallback { return fallback.host }
        guard let set = foundSets.first else {
            throw failures.first?.error ?? DBError.connection("None of the servers can serve queries.")
        }
        let wantsSecondary = isReadOnly && options.readPreference.mode != .primary && options.readPreference.mode != .primaryPreferred
        var message = "The replica set “\(set)” has no \(wantsSecondary ? "server that matches the read preference" : "primary that can be reached")."
        if let reportedPrimary, let failure = failures.first(where: { $0.host == reportedPrimary }), !wantsSecondary {
            message += " Its primary is \(reportedPrimary): \(failure.error.localizedDescription)"
        }
        if !isReadOnly, options.readPreference.mode != .primary {
            message += " A connection that can write needs it. To read from another member with readPreference, set the connection to Read-only."
        }
        if !wantsSecondary { message += " To use one server as it is, add directConnection=true." }
        throw DBError.connection(message)
    }
}

