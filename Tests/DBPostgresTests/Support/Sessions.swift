import DBCore
import DBNet
@testable import DBPostgres
import Foundation
import Testing

extension FakePostgres {
    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }

    func config(_ change: (inout ConnectionConfig) -> Void = { _ in }) -> ConnectionConfig {
        var config = ConnectionConfig(name: "Test", engine: .postgres, hosts: [endpoint], username: "ana", password: "s3cret-Pass", database: "app",
                                      tls: TLSConfig(mode: .disable))
        change(&config)
        return config
    }

    func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), timeout: Duration = .seconds(10), tools: DBPostgres.PostgresTools = .init(),
                 _ change: (inout ConnectionConfig) -> Void = { _ in }) async throws -> PostgresSession {
        let config = config(change)
        return try await PostgresSession.connect(config: config, purpose: purpose, endpoint: endpoint, tlsServerName: "db.example.com", connectTimeout: timeout,
                                                 tools: tools)
    }

    /// The way that the app goes: the servers and the parameters of the connection say everything. This one is behind the name `host`.
    func connect(as host: String, port: Int? = nil, _ purpose: SessionPurpose = .interactive(readOnly: false), timeout: Duration = .seconds(10),
                 logins: CloudLogins = .shared, tools: DBPostgres.PostgresTools = .init(), _ change: (inout ConnectionConfig) -> Void = { _ in }) async throws -> PostgresSession {
        let config = config {
            $0.hosts = [HostPort(host: host, port: port ?? self.port)]
            $0.options["hostaddr"] = "127.0.0.1"
            change(&$0)
        }
        let reach: ConnectionTarget.Reach = { [self] _ in endpoint }
        return try await PostgresSession.connect(to: ConnectionTarget(config: config, connectTimeout: timeout, logins: logins, reach: port == nil ? nil : reach),
                                                 purpose: purpose, tools: tools)
    }

    /// Statements that tests care about: without what each connection runs when it opens.
    func statements(after marker: Int) -> [String] { Array(statements.dropFirst(marker)) }

    /// Waits for something that happens on the server.
    func eventually(_ what: Comment, _ condition: @Sendable (Record) -> Bool) async throws {
        for _ in 0..<1000 {
            if condition(record.current) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record(what)
    }
}

/// The `DBError` that `body` throws.
func dbError<Value>(_ body: () async throws -> Value) async -> DBError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error as? DBError
    }
}

extension DBError {
    var serverError: ServerError? { if case .server(let error) = self { error } else { nil } }
    var isOutcomeUnknown: Bool { if case .outcomeUnknown = self { true } else { false } }
    var isConnection: Bool { if case .connection = self { true } else { false } }
    var isAuthentication: Bool { if case .authentication = self { true } else { false } }
    var isProtocolViolation: Bool { if case .protocolViolation = self { true } else { false } }
    var isUnsupported: Bool { if case .unsupported = self { true } else { false } }
    var isTimeout: Bool { if case .timeout = self { true } else { false } }
    var isConflict: Bool { if case .conflict = self { true } else { false } }
}

enum OID {
    static let bool = 16, bytea = 17, int8 = 20, int2 = 21, int4 = 23, text = 25, oid = 26, json = 114, float8 = 701, money = 790
    static let varchar = 1043, date = 1082, timestamptz = 1184, numeric = 1700, uuid = 2950, jsonb = 3802, int4Array = 1007
}
