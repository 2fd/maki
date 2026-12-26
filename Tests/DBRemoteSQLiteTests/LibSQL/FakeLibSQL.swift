import DBCore
import DBNet
import Foundation
import SQLite3
import Synchronization
@testable import DBRemoteSQLite

/// A server of libSQL, as its protocol and the source of `sqld` say it, over the SQLite of this Mac: each stream has a connection of its own.
/// https://github.com/tursodatabase/turso/blob/main/serverless/PROTOCOL.md
final class FakeLibSQL: Sendable {
    static let full = "eyJhbGciOiJFZERTQSJ9.eyJhIjoicncifQ.c2ln", reader = "eyJhbGciOiJFZERTQSJ9.eyJhIjoicm8ifQ.c2ln"

    struct Rules: Sendable {
        /// Before the usual answer. `true` if it answered.
        var answer: (@Sendable (LoopbackServer.Request, Peer) async throws -> Bool)?
        /// `tursodb --sync-server`: one page, one connection for everybody, and no count of changes.
        var isSyncServer = false
        /// Another program than `sqld`.
        var version: String? = "sqld 0.24.33 (abcdef 2026-01-01)\n"
        var token: String?
        var baseURL: String?
        /// A transaction only gets this many requests.
        var longestTransaction = Int.max
        /// After this many requests, another client wants to write. The next one says that the transaction timed out in each of its statements, whatever their
        /// conditions are. https://github.com/tursodatabase/libsql/blob/main/libsql-server/src/connection/connection_core.rs
        var requestsUntilTimeout = Int.max
        /// The body of a cursor is cut after these rows, once.
        var cutAfter: Int?
        var saysThatNothingReads = false
        var encryptionKey: String?
        /// Before each statement.
        var onStatement: (@Sendable (String) -> Void)?
    }

    private final class Stream: Sendable {
        let engine: RealSQLite
        let requests = Mutex(0)
        init(_ path: String) throws {
            engine = try RealSQLite(path: path)
            sqlite3_busy_timeout(engine.pointer, 2000)
            try engine.script("PRAGMA foreign_keys = ON")
        }
    }
    private struct State {
        var rules: Rules
        var streams: [String: Stream] = [:]
        var statements: [String] = []
        var closed = 0
    }

    let engine: RealSQLite
    private let path: String
    private let state: Mutex<State>
    private let box = Box()
    private final class Box: Sendable { let server = Mutex<LoopbackServer?>(nil) }
    var server: LoopbackServer { box.server.withLock { $0! } }
    /// Many tests only keep the session. What stays in the disk goes away with the process.
    private static let alive = Mutex<[FakeLibSQL]>([])
    private static let cleaning: Void = { atexit { FakeLibSQL.alive.withLock { $0 }.forEach { $0.removeFiles() } } }()

    init(_ sql: String = .shop, rules: Rules = Rules()) async throws {
        path = "\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/libsql-\(UUID().uuidString).db"
        engine = try RealSQLite("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;", path: path)
        try engine.script(sql)
        // Without a read, the connection to an empty file does not have the log open. Then the last stream that closes takes the file for itself to put the log
        // away, and who reads at that moment is told that the file is locked, or that a table is not there.
        _ = try engine.texts("SELECT count(*) FROM sqlite_schema")
        state = Mutex(State(rules: rules))
        let server = try await LoopbackServer { [weak self] request, peer in try await self?.answer(request, peer) }
        box.server.withLock { $0 = server }
    }

    private func removeFiles() { for end in ["", "-wal", "-shm"] { unlink(path + end) } }
    deinit { removeFiles() }

    func hrana(token: String? = nil, encryptionKey: String? = nil) throws -> HranaServer {
        HranaServer(address: try HranaAddress(HostPort(host: "127.0.0.1", port: server.port), isEncrypted: false), token: token, encryptionKey: encryptionKey,
                    http: HTTPClient(hosts: HTTPHosts(["127.0.0.1"])))
    }

    func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), token: String? = nil) async throws -> LibSQLSession {
        _ = Self.cleaning
        Self.alive.withLock { $0.append(self) }
        return try await LibSQLSession.connect(try hrana(token: token), purpose: purpose, timeout: .seconds(20), patience: .init(statement: .seconds(4), page: .seconds(1)))
    }

    func change(_ body: (inout Rules) -> Void) { state.withLock { body(&$0.rules) } }
    /// What it was asked to run or to describe.
    var statements: [String] { state.withLock { $0.statements } }
    var openStreams: Int { state.withLock { $0.streams.count } }
    var openTransactions: Int { state.withLock { $0.streams.values.count { !$0.engine.isAutocommit } } }
    var closedStreams: Int { state.withLock { $0.closed } }

    // MARK: Requests

    private struct Refused: Error { let status: Int; let body: String }
    private enum Line { case text(String), cut }

    private func answer(_ request: LoopbackServer.Request, _ peer: Peer) async throws {
        let rules = state.withLock { $0.rules }
        if request.path == "/version" {
            guard let version = rules.version, !rules.isSyncServer else { return try await peer.answer("Not found", status: 404) }
            return try await peer.answer(version, headers: ["Content-Type": "text/plain"])
        }
        if let token = rules.token, request.token != token, request.token != Self.reader {
            return try await peer.answer(#"{"error":"Unauthorized: `The JWT is invalid`"}"#, status: 401)
        }
        if let key = rules.encryptionKey, request.headers["x-turso-encryption-key"] != key { return try await peer.answer(#"{"error":"encryption key required"}"#, status: 400) }
        if let answer = rules.answer, try await answer(request, peer) { return }
        do {
            switch (request.path, rules.isSyncServer) {
            case ("/v3/pipeline", false): try await peer.answer(try pipeline(request, rules))
            case ("/v3/cursor", false):
                let lines = try cursor(request, rules)
                try await peer.startChunks()
                for line in lines {
                    guard case .text(let text) = line else { return peer.reset() }
                    try await peer.chunk(text + "\n")
                }
                try await peer.endChunks()
            case ("/v2/pipeline", true): try await peer.answer(try syncPipeline(request, rules))
            default: try await peer.answer(#"{"error":"not found"}"#, status: 404)
            }
        } catch let refused as Refused { try await peer.answer(refused.body, status: refused.status) }
    }

    /// The stream of a baton, which is good once.
    private func stream(_ request: LoopbackServer.Request, _ rules: Rules) throws -> Stream {
        guard let baton = request.json["baton"] as? String else { return try Stream(path) }
        guard let stream = state.withLock({ $0.streams.removeValue(forKey: baton) }) else {
            throw Refused(status: 400, body: #"{"message":"The stream has expired due to inactivity","code":"STREAM_EXPIRED"}"#)
        }
        if !stream.engine.isAutocommit, stream.requests.withLock({ $0 += 1; return $0 }) > rules.longestTransaction {
            throw Refused(status: 404, body: #"{"error":"stream not found: \#(baton)"}"#)
        }
        return stream
    }

    private func keep(_ stream: Stream) -> String {
        let baton = UUID().uuidString
        state.withLock { $0.streams[baton] = stream }
        return baton
    }

    // MARK: Statements

    private struct Problem: Error { let message: String; let code: String }

    private func note(_ sql: String, _ rules: Rules) {
        state.withLock { $0.statements.append(sql) }
        rules.onStatement?(sql)
    }

    private func isAllowed(_ sql: String, _ engine: RealSQLite, token: String?) -> Bool {
        guard token == Self.reader else { return true }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(engine.pointer, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return true }
        return sqlite3_stmt_readonly(statement) != 0 && !sql.uppercased().hasPrefix("PRAGMA USER_VERSION")
    }

    private static func problem(_ error: any Error, _ sql: String) -> Problem {
        guard let failure = error as? RealSQLite.Failure else { return error as? Problem ?? Problem(message: "?", code: "INTERNAL") }
        if failure.message.contains("syntax error") {
            let before = sql.utf8.prefix(max(0, failure.offset)).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            return Problem(message: "SQL string could not be parsed: \(failure.message) around L\(before.count):\((before.last?.count ?? 0) + 1)", code: "SQL_PARSE_ERROR")
        }
        if failure.offset >= 0 { return Problem(message: "SQL input error: \(failure.message) (at offset \(failure.offset))", code: "SQL_INPUT_ERROR") }
        return Problem(message: "SQLite error: \(failure.message)", code: codeName(failure.code))
    }

    private func execute(_ sql: String, on engine: RealSQLite) throws -> RealSQLite.Output {
        do {
            let (output, rest) = try engine.run(sql.utf8)
            guard let output else { throw Problem(message: "SQL string does not contain any statement", code: "SQL_NO_STATEMENT") }
            guard rest.allSatisfy({ [0x20, 0x0A, 0x3B].contains($0) }) else { throw Problem(message: "SQL string contains more than one statement", code: "SQL_MANY_STATEMENTS") }
            return output
        } catch { throw Self.problem(error, sql) }
    }

    private static func json(_ value: RealSQLite.Value) throws -> String {
        switch value {
        case .null: return #"{"type":"null"}"#
        case .integer(let number): return #"{"type":"integer","value":"\#(number)"}"#
        case .real(let number): return #"{"type":"float","value":\#(number.isFinite ? number.description : "null")}"#
        case .text(let data):
            guard let text = String(validating: data, as: UTF8.self) else { throw Problem(message: "not UTF-8", code: "") }
            return #"{"type":"text","value":\#(text.asJSON)}"#
        case .blob(let data): return #"{"type":"blob","base64":"\#(data.base64EncodedString().replacing("=", with: ""))"}"#
        }
    }
    private static func columns(_ output: RealSQLite.Output) -> String {
        "[\(output.columns.map { #"{"name":\#($0.name.asJSON),"decltype":\#($0.declared?.asJSON ?? "null")}"# }.joined(separator: ","))]"
    }
    private static func json(_ error: any Error) -> String {
        let problem = error as? Problem ?? Problem(message: "?", code: "INTERNAL")
        return #"{"message":\#(problem.message.asJSON),"code":"\#(problem.code)"}"#
    }
    private static func result(_ output: RealSQLite.Output, countsChanges: Bool = true) throws -> String {
        let rows = try output.rows.map { "[\(try $0.map(json).joined(separator: ","))]" }.joined(separator: ",")
        return #"{"cols":\#(columns(output)),"rows":[\#(rows)],"affected_row_count":\#(countsChanges ? output.changes : 0),"last_insert_rowid":"3","replication_index":null,"rows_read":\#(output.rows.count),"rows_written":\#(output.changes),"query_duration_ms":0.1}"#
    }

    // MARK: Conditions

    private func holds(_ condition: [String: Any]?, _ done: [Bool?], _ engine: RealSQLite) -> Bool {
        guard let condition else { return true }
        let step = condition["step"] as? Int ?? 0
        return switch condition["type"] as? String {
        case "ok": done[step] == true
        case "error": done[step] != true
        case "not": !holds(condition["cond"] as? [String: Any] ?? [:], done, engine)
        case "is_autocommit": engine.isAutocommit
        default: false
        }
    }

    private func steps(_ batch: Any?) -> [(condition: [String: Any]?, sql: String)] {
        ((batch as? [String: Any])?["steps"] as? [[String: Any]] ?? []).map { ($0["condition"] as? [String: Any], ($0["stmt"] as? [String: Any])?["sql"] as? String ?? "") }
    }

    // MARK: Pages

    private func batch(_ value: Any?, on engine: RealSQLite, _ rules: Rules) -> String {
        var done: [Bool?] = [], results: [String] = [], errors: [String] = []
        for step in steps(value) {
            guard holds(step.condition, done, engine) else {
                done.append(nil); results.append("null"); errors.append("null")
                continue
            }
            note(step.sql, rules)
            do {
                results.append(try Self.result(try execute(step.sql, on: engine), countsChanges: !rules.isSyncServer)); errors.append("null"); done.append(true)
            } catch { results.append("null"); errors.append(Self.json(error)); done.append(false) }
        }
        return #"{"step_results":[\#(results.joined(separator: ","))],"step_errors":[\#(errors.joined(separator: ","))],"replication_index":null}"#
    }

    private func pipeline(_ request: LoopbackServer.Request, _ rules: Rules) throws -> String {
        let stream = try stream(request, rules), engine = stream.engine
        var results: [String] = [], isOpen = true
        let isTimedOut = !engine.isAutocommit && stream.requests.withLock { $0 } > rules.requestsUntilTimeout, timeout = Problem(message: "Transaction timed out", code: "TRANSACTION_TIMEOUT")
        if isTimedOut { try engine.script("ROLLBACK") }
        func ok(_ type: String, _ fields: String = "") { results.append(#"{"type":"ok","response":{"type":"\#(type)"\#(fields)}}"#) }
        func failed(_ error: any Error) { results.append(#"{"type":"error","error":\#(Self.json(error))}"#) }

        for item in request.json["requests"] as? [[String: Any]] ?? [] {
            let sql = (item["stmt"] as? [String: Any])?["sql"] as? String ?? item["sql"] as? String ?? ""
            let all = item["type"] as? String == "batch" ? steps(item["batch"]).map(\.sql) : [sql]
            guard all.allSatisfy({ isAllowed($0, engine, token: request.token) }) else { throw Refused(status: 403, body: #"{"error":"Authorization forbidden: `Current session is not authorized to write`"}"#) }
            switch item["type"] as? String {
            case "execute" where isTimedOut: failed(timeout)
            case "batch" where isTimedOut:
                let nothing = all.map { _ in "null" }.joined(separator: ","), errors = all.map { _ in Self.json(timeout) }.joined(separator: ",")
                ok("batch", #","result":{"step_results":[\#(nothing)],"step_errors":[\#(errors)],"replication_index":null}"#)
            case "execute":
                note(sql, rules)
                do { ok("execute", #","result":\#(try Self.result(try execute(sql, on: engine)))"#) } catch { failed(error) }
            case "batch": ok("batch", #","result":\#(batch(item["batch"], on: engine, rules))"#)
            case "describe":
                note(sql, rules)
                do {
                    let isReadOnly = try Self.describe(sql, engine) && !rules.saysThatNothingReads
                    ok("describe", #","result":{"params":[],"cols":[],"is_explain":false,"is_readonly":\#(isReadOnly)}"#)
                } catch { failed(error) }
            case "get_autocommit": ok("get_autocommit", #","is_autocommit":\#(engine.isAutocommit)"#)
            case "close":
                isOpen = false
                state.withLock { $0.closed += 1 }
                ok("close")
            default: throw Refused(status: 400, body: "The request body is invalid")
            }
        }
        let baton = isOpen ? "\"\(keep(stream))\"" : "null"
        return #"{"baton":\#(baton),"base_url":\#(rules.baseURL?.asJSON ?? "null"),"results":[\#(results.joined(separator: ","))]}"#
    }

    private static func describe(_ sql: String, _ engine: RealSQLite) throws -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(engine.pointer, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw problem(engine.failure, sql) }
        return sqlite3_stmt_readonly(statement) != 0
    }

    private func cursor(_ request: LoopbackServer.Request, _ rules: Rules) throws -> [Line] {
        let stream = try stream(request, rules), engine = stream.engine, steps = steps(request.json["batch"])
        if !engine.isAutocommit, stream.requests.withLock({ $0 }) > rules.requestsUntilTimeout {
            try engine.script("ROLLBACK")
            let error = Self.json(Problem(message: "Transaction timed out", code: "TRANSACTION_TIMEOUT"))
            return [.text(#"{"baton":"\#(keep(stream))","base_url":null}"#)] + steps.indices.map { .text(#"{"type":"step_error","step":\#($0),"error":\#(error)}"#) }
        }
        for step in steps {
            // What it cannot parse never becomes a program, and the stream goes away with the error.
            do { _ = try Self.describe(step.sql, engine) } catch let problem as Problem where problem.code == "SQL_PARSE_ERROR" {
                throw Refused(status: 500, body: #"{"error":\#("Internal Error: `\(problem.message)`".asJSON)}"#)
            } catch {}
        }
        var lines = [Line.text(#"{"baton":"\#(keep(stream))","base_url":\#(rules.baseURL?.asJSON ?? "null")}"#)], done: [Bool?] = [], rows = 0
        guard steps.allSatisfy({ isAllowed($0.sql, engine, token: request.token) }) else { return lines + [.cut] }
        for (index, step) in steps.enumerated() {
            guard holds(step.condition, done, engine) else { done.append(nil); continue }
            note(step.sql, rules)
            do {
                let output = try execute(step.sql, on: engine)
                lines.append(.text(#"{"type":"step_begin","step":\#(index),"cols":\#(Self.columns(output))}"#))
                for row in output.rows {
                    if let limit = rules.cutAfter, rows == limit {
                        change { $0.cutAfter = nil }
                        return lines + [.cut]
                    }
                    rows += 1
                    guard let values = try? row.map(Self.json) else { return lines + [.cut] }
                    lines.append(.text(#"{"type":"row","row":[\#(values.joined(separator: ","))]}"#))
                }
                lines.append(.text(#"{"type":"step_end","affected_row_count":\#(output.changes),"last_insert_rowid":3}"#))
                done.append(true)
            } catch {
                lines.append(.text(#"{"type":"step_error","step":\#(index),"error":\#(Self.json(error))}"#))
                done.append(false)
            }
        }
        return lines
    }

    private func syncPipeline(_ request: LoopbackServer.Request, _ rules: Rules) throws -> String {
        let items = request.json["requests"] as? [[String: Any]] ?? []
        guard items.allSatisfy({ ["execute", "batch"].contains($0["type"] as? String) }) else { throw Refused(status: 500, body: "unsupported request") }
        let results = items.map { item in
            let sql = (item["stmt"] as? [String: Any])?["sql"] as? String ?? ""
            if item["type"] as? String == "batch" { return #"{"type":"ok","response":{"type":"batch","result":\#(batch(item["batch"], on: engine, rules))}}"# }
            note(sql, rules)
            do { return #"{"type":"ok","response":{"type":"execute","result":\#(try Self.result(try execute(sql, on: engine), countsChanges: false))}}"# } catch {
                return #"{"type":"error","error":\#(Self.json(error))}"#
            }
        }
        return #"{"baton":null,"base_url":null,"results":[\#(results.joined(separator: ","))]}"#
    }
}
