import DBCore
import DBLanguage
import DBNet
import Foundation
import Testing
@testable import DBMongo

extension ConnectionConfig {
    static func mongo(_ hosts: [HostPort] = [HostPort(host: "127.0.0.1", port: 27017)], username: String? = nil, password: String? = nil,
                      database: String? = "shop", options: [String: String] = [:]) -> ConnectionConfig {
        ConnectionConfig(name: "test", engine: .mongodb, hosts: hosts, username: username, password: password, database: database,
                         tls: TLSConfig(mode: .disable), options: options)
    }
}

func connect(_ server: FakeServer, purpose: SessionPurpose = .interactive(readOnly: false), username: String? = nil, password: String? = nil,
             database: String? = "shop", options: [String: String] = [:], timeout: Duration = .seconds(5)) async throws -> MongoSession {
    let config = ConnectionConfig.mongo([server.endpoint], username: username, password: password, database: database, options: options)
    return try await MongoSession.connect(config: config, purpose: purpose, endpoint: server.endpoint, tlsServerName: "127.0.0.1", connectTimeout: timeout)
}

/// The error of an operation that must fail.
func failure(_ operation: () async throws -> some Any, sourceLocation: SourceLocation = #_sourceLocation) async -> DBError? {
    do {
        _ = try await operation()
        Issue.record("it did not fail", sourceLocation: sourceLocation)
        return nil
    } catch let error as DBError {
        return error
    } catch {
        Issue.record("not a DBError: \(error)", sourceLocation: sourceLocation)
        return nil
    }
}

func eventually(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<400 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("it never happened", sourceLocation: sourceLocation)
}

func documents(_ range: Range<Int32>) -> [MongoDocument] { range.map { ["_id": .int32($0), "name": .string("name \($0)")] } }

extension MongoDocument {
    /// Without what the driver adds to every command.
    var body: MongoDocument { MongoDocument(filter { !["$db", "$readPreference"].contains($0.key) }) }
}

extension DBError {
    enum Kind { case connection, authentication, tls, tunnel, server, syntax, timeout, cancelled, outcomeUnknown, unsupported, conflict, protocolViolation, file }
    var kind: Kind {
        switch self {
        case .connection: .connection
        case .authentication: .authentication
        case .tls: .tls
        case .tunnel: .tunnel
        case .server: .server
        case .syntax: .syntax
        case .timeout: .timeout
        case .cancelled: .cancelled
        case .outcomeUnknown: .outcomeUnknown
        case .unsupported: .unsupported
        case .conflict: .conflict
        case .protocolViolation: .protocolViolation
        case .file: .file
        }
    }
    var message: String { localizedDescription }
}
