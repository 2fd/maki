import DBCore
import DBRedis
import Foundation
import Testing

extension FakeRedis {
    func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), database: String? = nil, username: String? = nil,
                 password: String? = nil, timeout: Duration = .seconds(5)) async throws -> RedisSession {
        // The host in the configuration is not the one to connect to, as when there is a tunnel.
        let config = ConnectionConfig(name: "Test", engine: .redis, hosts: [HostPort(host: "redis.invalid", port: 6379)], username: username,
                                      password: password, database: database, tls: TLSConfig(mode: .disable))
        return try await RedisSession.connect(config: config, purpose: purpose, endpoint: endpoint, tlsServerName: "redis.invalid",
                                              connectTimeout: timeout)
    }
}

extension RedisSession {
    /// Runs one command and returns its result.
    func run(_ text: String, rows: Int? = nil, timeout: Duration? = nil) async throws -> ResultSet {
        let results = try await execute(text, options: ExecuteOptions(rowLimit: rows, timeout: timeout))
        #expect(results.count == 1)
        return try #require(results.first)
    }
}

/// The error of an operation that must fail.
func failure(_ operation: () async throws -> some Any, _ location: SourceLocation = #_sourceLocation) async -> DBError? {
    do {
        _ = try await operation()
        Issue.record("expected an error", sourceLocation: location)
        return nil
    } catch {
        if let error = error as? DBError { return error }
        Issue.record("unexpected error: \(error)", sourceLocation: location)
        return nil
    }
}

extension DBError {
    var message: String { errorDescription ?? "" }
    var isConnection: Bool { if case .connection = self { true } else { false } }
    var isAuthentication: Bool { if case .authentication = self { true } else { false } }
    var isUnsupported: Bool { if case .unsupported = self { true } else { false } }
    var isConflict: Bool { if case .conflict = self { true } else { false } }
    var isProtocolViolation: Bool { if case .protocolViolation = self { true } else { false } }
    var isOutcomeUnknown: Bool { if case .outcomeUnknown = self { true } else { false } }
    var isTimeout: Bool { if case .timeout = self { true } else { false } }
    var serverError: ServerError? { if case .server(let error) = self { error } else { nil } }
}

extension ResultSet {
    var names: [String] { columns.map(\.name) }
    var texts: [[String?]] { rows.map { $0.map(\.displayText) } }
}

func bytes(_ text: String) -> Data { Data(text.utf8) }
