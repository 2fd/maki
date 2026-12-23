import CryptoKit
import DBCore
import DBNet
import Foundation
import SQLite3
import Synchronization
@testable import DBRemoteSQLite

/// The API of D1 as its documentation says it, over the SQLite of this Mac with the limits of D1.
/// https://developers.cloudflare.com/api/resources/d1/ and https://developers.cloudflare.com/d1/platform/limits/
final class FakeD1: Sendable {
    static let account = "0123456789abcdef0123456789abcdef", database = "11111111-2222-4333-8444-555555555555"
    static let reader = "cfut_FAKEreaderFAKEreaderFAKEreaderFAKEreader", writer = "cfut_FAKEwriterFAKEwriterFAKEwriterFAKEwriter"

    struct Rules: Sendable {
        /// Instead of an answer for `/raw`.
        var raw: (@Sendable (LoopbackServer.Request, Peer) async throws -> Bool)?
        /// It splits what it gets at every semicolon, also inside of a string.
        var splitsBadly = false
        /// Every statement says that it wrote.
        var reportsWrites = false
        var headers: [String: String] = [:]
        var largestResult = 50_000_000
        /// What the token of the import page gets instead of its usual answer.
        var importAnswer: (status: Int, body: String)?
        var uploadHost: String?
        var forgetsImports = false
    }

    private struct State {
        var rules = Rules()
        var uploads: [String: Data] = [:]
        var polls = 0
        var importError: String?
    }

    let engine: RealSQLite
    private let state = Mutex(State())
    private let box: Box
    var server: LoopbackServer { box.server.withLock { $0! } }

    private final class Box: Sendable { let server = Mutex<LoopbackServer?>(nil) }

    init(_ sql: String = .shop, rules: Rules = Rules()) async throws {
        engine = try RealSQLite("PRAGMA foreign_keys = ON; CREATE TABLE _cf_KV (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID;")
        try engine.script(sql)
        state.withLock { $0.rules = rules }
        for (limit, value) in [(SQLITE_LIMIT_SQL_LENGTH, 100_000), (SQLITE_LIMIT_LENGTH, 2_000_000), (SQLITE_LIMIT_COLUMN, 100), (SQLITE_LIMIT_VARIABLE_NUMBER, 100),
                               (SQLITE_LIMIT_COMPOUND_SELECT, 5), (SQLITE_LIMIT_FUNCTION_ARG, 127), (SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 50), (SQLITE_LIMIT_EXPR_DEPTH, 100)] {
            sqlite3_limit(engine.pointer, Int32(limit), Int32(value))
        }
        box = Box()
        let server = try await LoopbackServer { [weak self] request, peer in try await self?.answer(request, peer) }
        box.server.withLock { $0 = server }
    }

    func service(_ token: String = writer) throws -> D1Service {
        try D1Service(D1Database(accountID: Self.account, databaseID: Self.database), token: token, http: HTTPClient(hosts: HTTPHosts(["127.0.0.1"])),
                      storage: HTTPClient(hosts: HTTPHosts(["127.0.0.1"])), address: server.url.appending(path: "client/v4"))
    }

    /// Many tests only keep the session.
    private static let alive = Mutex<[FakeD1]>([])

    func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), token: String = writer) async throws -> D1Session {
        Self.alive.withLock { $0.append(self) }
        return try await D1Session.connect(try service(token), purpose: purpose, timeout: .seconds(20), importPace: .milliseconds(5))
    }

    /// What `/raw` got.
    var statements: [[(sql: String, params: [String])]] {
        server.requests.filter { $0.path.hasSuffix("/raw") }.map { request in
            (request.json["batch"] as? [[String: Any]] ?? [request.json]).map { ($0["sql"] as? String ?? "", $0["params"] as? [String] ?? []) }
        }
    }

    func change(_ body: (inout Rules) -> Void) { state.withLock { body(&$0.rules) } }

    // MARK: Requests

    private static let noScope = #"{"success":false,"errors":[{"code":10000,"message":"Authentication error"}],"messages":[],"result":null}"#

    private func answer(_ request: LoopbackServer.Request, _ peer: Peer) async throws {
        if request.path.hasPrefix("/upload/") { return try await takeUpload(request, peer) }
        let rules = state.withLock { $0.rules }, root = "/client/v4/accounts/\(Self.account)/d1/database/"
        guard request.token == Self.reader || request.token == Self.writer else {
            return try await peer.answer(#"{"success":false,"errors":[{"code":1000,"message":"Invalid API Token"}],"messages":[],"result":null}"#, status: 401)
        }
        guard request.path.hasPrefix(root) else {
            return try await peer.answer(#"{"success":false,"errors":[{"code":7003,"message":"No route for the URI"}],"messages":[],"result":null}"#, status: 404)
        }
        let parts = request.path.dropFirst(root.count).split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.first == Self.database else {
            return try await peer.answer(#"{"success":false,"errors":[{"code":7404,"message":"The database was not found"}],"messages":[],"result":null}"#, status: 404)
        }
        switch parts.last {
        case "raw":
            if let raw = rules.raw, try await raw(request, peer) { return }
            let (body, status) = state.withLock { _ in runRaw(request, rules) }
            try await peer.answer(body, status: status, headers: rules.headers)
        case "import":
            guard request.token == Self.writer else { return try await peer.answer(Self.noScope, status: 403) }
            if let answer = rules.importAnswer { return try await peer.answer(answer.body, status: answer.status) }
            let body = state.withLock { runImport(request.json, &$0) }
            try await peer.answer(body)
        case "time_travel/bookmark":
            let changes = state.withLock { _ in sqlite3_total_changes(engine.pointer) }
            try await peer.answer(#"{"success":true,"errors":[],"messages":[],"result":{"bookmark":"\#(String(format: "%08x", changes))-0000001a"}}"#)
        default: try await peer.answer(Self.noScope, status: 403)
        }
    }

    // MARK: /raw

    private func runRaw(_ request: LoopbackServer.Request, _ rules: Rules) -> (String, Int) {
        let isReader = request.token == Self.reader, before = sqlite3_total_changes64(engine.pointer)
        var results: [String] = []
        do {
            try engine.script("SAVEPOINT request")
            sqlite3_set_authorizer(engine.pointer, authorize, nil)
            defer { sqlite3_set_authorizer(engine.pointer, nil, nil) }
            for query in request.json["batch"] as? [[String: Any]] ?? [request.json] {
                let sql = query["sql"] as? String ?? "", parameters = query["params"] as? [String] ?? []
                for piece in rules.splitsBadly ? sql.split(separator: ";").map({ Data($0.utf8) }) : [Data(sql.utf8)] {
                    var rest = piece
                    while case let (output, tail) = try engine.run(rest, parameters: parameters), let output {
                        results.append(Self.result(output, writes: rules.reportsWrites))
                        rest = tail
                    }
                }
            }
            sqlite3_set_authorizer(engine.pointer, nil, nil)
            if isReader, sqlite3_total_changes64(engine.pointer) != before {
                try engine.script("ROLLBACK TO request; RELEASE request")
                return (#"{"success":false,"errors":[{"code":7500,"message":"You do not have permission to perform this operation"}],"messages":[],"result":null}"#, 400)
            }
            try engine.script("RELEASE request")
        } catch {
            let failure = error as? RealSQLite.Failure ?? .init(code: 1, message: "?", offset: -1)
            sqlite3_set_authorizer(engine.pointer, nil, nil)
            try? engine.script("ROLLBACK TO request; RELEASE request")
            let place = failure.offset >= 0 ? " at offset \(failure.offset)" : ""
            return (#"{"success":false,"errors":[{"code":7500,"message":\#("\(failure.message)\(place): \(codeName(failure.code))".asJSON)}],"messages":[],"result":null}"#, 400)
        }
        let list = "[\(results.joined(separator: ","))]"
        guard list.utf8.count <= rules.largestResult else {
            return (#"{"success":false,"errors":[{"code":7500,"message":"D1 query result exceeded the maximum response size limit of 50 MB"}],"messages":[],"result":null}"#, 400)
        }
        return (#"{"result":\#(list),"errors":[],"messages":[],"success":true}"#, 200)
    }

    private static func result(_ output: RealSQLite.Output, writes: Bool) -> String {
        let columns = output.columns.map(\.name.asJSON).joined(separator: ","), rows = output.rows.map { "[\($0.map(json).joined(separator: ","))]" }.joined(separator: ",")
        let written = output.changes + (writes ? 1 : 0)
        return #"{"results":{"columns":[\#(columns)],"rows":[\#(rows)]},"success":true,"meta":{"served_by":"v3-prod","served_by_region":"ENAM","served_by_primary":true,"timings":{"sql_duration_ms":0.21},"duration":0.21,"changes":\#(output.changes),"last_row_id":3,"changed_db":\#(written > 0),"size_after":12288,"rows_read":\#(output.rows.count * 2),"rows_written":\#(written)}}"#
    }

    private static func json(_ value: RealSQLite.Value) -> String {
        switch value {
        case .null: "null"
        case .integer(let number): javaScript(Double(number))
        case .real(let number): number.isFinite ? javaScript(number) : "null"
        case .text(let data): String(decoding: data, as: UTF8.self).asJSON
        case .blob(let data): "[\(data.map(String.init).joined(separator: ","))]"
        }
    }

    /// As `JSON.stringify` writes a number: the shortest digits that give it back, and no exponent below 10^21.
    static func javaScript(_ number: Double) -> String {
        guard number == number.rounded(), abs(number) < 1e21 else { return number.description }
        let text = number.magnitude.description.split(separator: "e"), digits = text[0].split(separator: ".")
        let sign = number < 0 ? "-" : ""
        guard text.count == 2, let exponent = Int(text[1]) else { return sign + digits[0] }
        let all = digits[0] + (digits.count > 1 && digits[1] != "0" ? digits[1] : "")
        return sign + all + String(repeating: "0", count: exponent + 1 - all.count)
    }

    // MARK: /import

    private func runImport(_ order: [String: Any], _ state: inout State) -> String {
        func reply(_ fields: String) -> String { #"{"success":true,"errors":[],"messages":[],"result":{"type":"import",\#(fields)}}"# }
        let etag = order["etag"] as? String ?? ""
        switch order["action"] as? String {
        case "init":
            let host = state.rules.uploadHost ?? "http://127.0.0.1:\(server.port)"
            return reply(#""success":true,"filename":"\#(etag).sql","upload_url":"\#(host)/upload/\#(etag).sql?X-Amz-Signature=signed-secret""#)
        case "ingest":
            guard let file = state.uploads["\(etag).sql"] else { return reply(#""success":false,"error":"The file is not there.""#) }
            (state.importError, state.polls) = (nil, 0)
            do { try ingest(file) } catch { state.importError = (error as? RealSQLite.Failure)?.message ?? "?" }
            return reply(#""success":true,"status":"active","at_bookmark":"0000007b-0000b26e","messages":["Processed 0 queries."]"#)
        default:
            guard order["current_bookmark"] as? String == "0000007b-0000b26e", !state.rules.forgetsImports else { return reply(#""success":false,"error":"Not currently importing anything.""#) }
            state.polls += 1
            if state.polls < 3 { return reply(#""success":true,"status":"active","at_bookmark":"0000007b-0000b26e""#) }
            if let error = state.importError { return reply(#""success":false,"status":"error","error":\#(error.asJSON)"#) }
            return reply(#""success":true,"status":"complete","result":{"num_queries":12,"final_bookmark":"0000007c-0000b26e","meta":{"changes":9}}"#)
        }
    }

    private func takeUpload(_ request: LoopbackServer.Request, _ peer: Peer) async throws {
        guard request.method == "PUT", request.headers["authorization"] == nil, request.path.hasSuffix("?X-Amz-Signature=signed-secret") else { return try await peer.answer("<Error/>", status: 403) }
        let name = String(request.path.dropFirst("/upload/".count).prefix { $0 != "?" })
        state.withLock { $0.uploads[name] = request.body }
        let etag = Insecure.MD5.hash(data: request.body).map { String(format: "%02x", $0) }.joined()
        try await peer.answer("", headers: ["ETag": "\"\(etag)\""])
    }

    /// All of it, or nothing.
    private func ingest(_ file: Data) throws {
        try engine.script("SAVEPOINT import")
        do {
            var rest = file
            while true {
                let line = String(decoding: rest.prefix(40), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if line.hasPrefix("BEGIN") || line.hasPrefix("COMMIT") || line.hasPrefix("SAVEPOINT") { throw RealSQLite.Failure(code: 1, message: "cannot start a transaction within a transaction", offset: -1) }
                // The statement alone: the limit is not for the file.
                let end = Self.statementEnd(rest)
                guard end > 0 else { break }
                guard end <= 100_000 else { throw RealSQLite.Failure(code: 18, message: "statement too long", offset: -1) }
                _ = try engine.run(rest.prefix(end))
                rest = Data(rest.dropFirst(end))
            }
            try engine.script("RELEASE import")
        } catch {
            try engine.script("ROLLBACK TO import; RELEASE import")
            throw error
        }
    }

    /// `sqlite3_complete` says it for each semicolon.
    private static func statementEnd(_ data: Data) -> Int {
        var end = 0
        while let next = data[(data.startIndex + end)...].firstIndex(of: UInt8(ascii: ";")) {
            end = next - data.startIndex + 1
            if sqlite3_complete(String(decoding: data.prefix(end), as: UTF8.self)) != 0 { return end }
        }
        return 0
    }
}

/// https://developers.cloudflare.com/d1/sql-api/sql-statements/
private func authorize(_: UnsafeMutableRawPointer?, action: Int32, first: UnsafePointer<CChar>?, second: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Int32 {
    let first = first.map { String(cString: $0) } ?? "", second = second.map { String(cString: $0) } ?? ""
    switch action {
    case SQLITE_TRANSACTION, SQLITE_SAVEPOINT, SQLITE_ATTACH, SQLITE_DETACH: return SQLITE_DENY
    case SQLITE_FUNCTION: return ["sqlite_version", "sqlite_source_id", "sqlite_offset", "load_extension"].contains(second) ? SQLITE_DENY : SQLITE_OK
    case SQLITE_READ: return first == "_cf_KV" ? SQLITE_DENY : SQLITE_OK
    case SQLITE_PRAGMA:
        return ["table_list", "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "quick_check", "foreign_key_check", "foreign_key_list", "case_sensitive_like",
                "ignore_check_constraints", "legacy_alter_table", "recursive_triggers", "reverse_unordered_selects", "foreign_keys", "defer_foreign_keys", "optimize",
                // Full-text tables ask it by themselves.
                "data_version"].contains(first) ? SQLITE_OK : SQLITE_DENY
    default: return SQLITE_OK
    }
}
