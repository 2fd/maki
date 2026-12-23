import DBCore
import DBNet
import Foundation

/// Cloudflare D1 (D1-*).
public enum D1Driver {
    /// Its session can dump and restore SQL.
    /// - Parameter config: Its endpoint is `.d1`, and the token of the API is its `password`.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, connectTimeout: Duration) async throws -> any DatabaseSession {
        guard case .d1(let database) = config.endpoint else { throw ConnectionProblem.wrongService }
        let service = try D1Service(database, token: config.password, http: HTTPClient(hosts: HTTPHosts(["api.cloudflare.com"])),
                                    storage: HTTPClient(hosts: HTTPHosts([], subdomainsOf: [D1Import.storageDomain])))
        return try await D1Session.connect(service, purpose: purpose, timeout: connectTimeout)
    }
}
