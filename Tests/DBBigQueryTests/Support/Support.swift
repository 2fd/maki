import DBCore
@testable import DBBigQuery
import DBNet
import Foundation
import Synchronization
import Testing

typealias Statement = FakeBigQuery.Statement

/// The login of a user in a file of its own, and sessions with a fake BigQuery.
final class Desk: Sendable {
    let server: FakeBigQuery
    private let file: URL

    init(_ configure: (inout FakeBigQuery.State) -> Void = { _ in }) throws {
        server = FakeBigQuery(configure)
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        file = URL(filePath: base, directoryHint: .isDirectory).appending(path: "dbbigquery-\(UUID().uuidString).json")
        try Data(#"{"type":"authorized_user","client_id":"id","client_secret":"client-secret","refresh_token":"1//refresh-secret","quota_project_id":"payer"}"#.utf8).write(to: file)
    }

    deinit { try? FileManager.default.removeItem(at: file) }

    static let place = BigQueryProject(project: "acme", dataset: "sales")
    static let quick = JobRunner.Pace(wait: .milliseconds(1), pause: .milliseconds(1), patience: .milliseconds(300), tries: 3, searches: 3)

    static func config(_ place: BigQueryProject = place, limit: Int64? = nil) -> ConnectionConfig {
        var config = ConnectionConfig(name: "Sales", engine: .bigquery, service: .bigQuery(place))
        config.authentication = .google(GoogleCredentials(source: .authorizedUser))
        if let limit { config.limits = QueryLimits(bytesPerQuery: limit) }
        return config
    }

    func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), _ place: BigQueryProject = place, limit: Int64? = nil,
                 pace: JobRunner.Pace = quick) async throws -> BigQuerySession {
        try await BigQuerySession.connect(config: Self.config(place, limit: limit), purpose: purpose, connectTimeout: .seconds(10), exchange: server,
                                          tokens: GoogleTokens(exchange: server, loginFile: file), pace: pace)
    }
}

let agent = SessionPurpose.agent(readOnly: true), agentThatWrites = SessionPurpose.agent(readOnly: false), person = SessionPurpose.interactive(readOnly: false)

func failure(_ operation: () async throws -> some Any) async -> DBError? {
    do { _ = try await operation() } catch { return error as? DBError ?? .protocolViolation("not a DBError: \(error)") }
    return nil
}

/// The text that the user gets, with everything in it.
func message(_ operation: () async throws -> some Any) async -> String {
    guard let error = await failure(operation) else { return "no error" }
    if case .server(let details) = error { return "\(error.localizedDescription) \(details.hint ?? "")" }
    return error.localizedDescription
}

/// Waits for something that another task does.
func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<2000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("it never happened")
}

func table(_ type: String = "TABLE", fields: String = #"[{"name":"id","type":"INTEGER","mode":"REQUIRED"},{"name":"name","type":"STRING"}]"#, _ more: String = "") -> String {
    #"{"type":"\#(type)","schema":{"fields":\#(fields)}\#(more.isEmpty ? "" : "," + more)}"#
}
func view(_ query: String, legacy: Bool = false) -> String {
    let text = (try? String(decoding: JSONEncoder().encode(query), as: UTF8.self)) ?? ""
    return table("VIEW", #""view":{"query":\#(text),"useLegacySql":\#(legacy)}"#)
}
func routine(_ body: String, language: String = "SQL", type: String = "SCALAR_FUNCTION", _ more: String = "") -> String {
    let text = (try? String(decoding: JSONEncoder().encode(body), as: UTF8.self)) ?? ""
    return #"{"routineType":"\#(type)","language":"\#(language)","definitionBody":\#(text)\#(more.isEmpty ? "" : "," + more)}"#
}

final class Counter: Sendable {
    private let value = Atomic(0)
    /// From 1.
    func next() -> Int { value.add(1, ordering: .relaxed).newValue }
}
