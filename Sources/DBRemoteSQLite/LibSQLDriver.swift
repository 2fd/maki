import DBCore
import DBNet
import Foundation

/// Turso and the other servers of libSQL, over Hrana (TUR-*).
public enum LibSQLDriver {
    /// The option with the key of a database that is encrypted with a key of the user.
    public static let encryptionKeyOption = "remote_encryption_key"

    /// Its session can dump and restore SQL.
    /// - Parameter config: Its endpoint is `.libSQL`, and the token is its `password`. `tls.mode` is `.disable` for `http`, which can only be for
    ///   a server of this Mac.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, connectTimeout: Duration) async throws -> any DatabaseSession {
        guard case .libSQL(let host) = config.endpoint else { throw ConnectionProblem.wrongService }
        let address = try HranaAddress(host, isEncrypted: config.tls.mode != .disable)
        // The server can send a stream to another host of Turso.
        let http = try await HTTPClient(hosts: HTTPHosts([host.host], subdomainsOf: address.isCloud ? ["turso.io"] : []), tls: config.tls)
        let server = HranaServer(address: address, token: config.password, encryptionKey: config.options[encryptionKeyOption], http: http)
        return try await LibSQLSession.connect(server, purpose: purpose, timeout: connectTimeout)
    }
}
