import DBCore
import DBNet

/// BigQuery (BQ-*) through its REST API.
public enum BigQueryDriver {
    /// Its session is `QueryEstimating` too, and says in `readOnlyGuarantee` whether BigQuery itself refuses the changes.
    ///
    /// - Parameter config: Its endpoint is `.bigQuery`, and its login is `Authentication.google`.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, connectTimeout: Duration) async throws -> any DatabaseSession {
        try await BigQuerySession.connect(config: config, purpose: purpose, connectTimeout: connectTimeout, exchange: HTTPClient(hosts: HTTPHosts([BigQueryService.host])), tokens: .shared)
    }
}
