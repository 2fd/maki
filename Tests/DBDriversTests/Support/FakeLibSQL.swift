import DBCore
import Foundation
import Synchronization

/// The first requests that a session of libSQL makes, as `sqld` answers them. https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md
final class FakeLibSQL: Sendable {
    /// Lets write.
    static let full = "full-token"
    /// Only lets read.
    static let reader = "reader-token"

    private final class Log: Sendable { let tokens = Mutex<[String?]>([]) }
    private let log = Log()
    let listener: FakeListener
    /// The one of each request.
    var tokens: [String?] { log.tokens.withLock { $0 } }

    init() async throws {
        let log = log
        listener = try await FakeListener { peer in
            while true {
                let (path, token, body) = try await Self.request(from: peer)
                log.tokens.withLock { $0.append(token) }
                peer.send(Self.answer(path, token, body))
            }
        }
    }

    private static func request(from peer: Peer) async throws -> (path: String, token: String?, body: String) {
        let path = try await peer.readLine().split(separator: " ")[1]
        var headers: [String: String] = [:]
        while case let line = try await peer.readLine(), !line.isEmpty {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts.last?.trimmingCharacters(in: .whitespaces)
        }
        let body = try await peer.read(headers["content-length"].flatMap { Int($0) } ?? 0)
        return (String(path), headers["authorization"]?.replacing("Bearer ", with: ""), String(decoding: body, as: UTF8.self))
    }

    private static func answer(_ path: String, _ token: String?, _ body: String) -> String {
        if path == "/version" { return http(200, "sqld 0.24.33 (abcdef 2026-01-01)\n") }
        guard token == full || token == reader else { return http(401, #"{"error":"Unauthorized: `The JWT is invalid`"}"#) }
        // It takes this for a change, although it only answers.
        if token == reader, body.contains("PRAGMA user_version") { return http(403, #"{"error":"Authorization forbidden: `Current session is not authorized to write`"}"#) }
        let result = #"{"cols":[{"name":"v","decltype":null}],"rows":[[{"type":"text","value":"3.47.0"}]],"affected_row_count":0,"last_insert_rowid":null}"#
        return http(200, #"{"baton":null,"base_url":null,"results":[{"type":"ok","response":{"type":"execute","result":\#(result)}},{"type":"ok","response":{"type":"close"}}]}"#)
    }

    private static func http(_ status: Int, _ body: String) -> String { "HTTP/1.1 \(status) Status\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)" }
}
