import DBBigQuery
import DBCore
import DBRemoteSQLite
import DBSQLite

/// The drivers of the connections that are not to a server with hosts and ports of its own (D12). Tests bring their own.
struct ServiceDrivers: Sendable {
    typealias Connect = @Sendable (_ config: ConnectionConfig, _ purpose: SessionPurpose, _ connectTimeout: Duration) async throws -> any DatabaseSession

    var file: Connect = SQLiteDriver.connect
    var d1: Connect = D1Driver.connect
    var libSQL: Connect = LibSQLDriver.connect
    var bigQuery: Connect = BigQueryDriver.connect
}
