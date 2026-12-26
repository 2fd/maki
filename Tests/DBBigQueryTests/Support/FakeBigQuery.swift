import DBCore
import DBNet
import Foundation
import Synchronization

/// Answers as Google documents that BigQuery and its login do. Nothing leaves this process.
///
/// - Scopes: https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/jobs/insert (and `query`, `cancel`)
/// - Jobs: https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/Job
/// - Errors: https://docs.cloud.google.com/bigquery/docs/error-messages
final class FakeBigQuery: HTTPExchanging {
    static let readOnly = GoogleScope.bigQueryReadOnly, full = GoogleScope.bigQuery, cloud = GoogleScope.cloudPlatform

    /// What a statement does.
    struct Statement: Sendable {
        struct Failure: Sendable { var status = 400; var reason: String; var message: String }
        var type: String? = "SELECT"
        var bytes: Int64 = 50 << 20
        var accuracy: String? = "PRECISE"
        var tables: [String] = [], views: [String] = [], routines: [String] = []
        /// Without one, it only runs where the request says, or in the US.
        var location: String?
        /// `INFORMATION_SCHEMA` and dynamic SQL are only looked for where the request says, or in the US.
        var isFoundEverywhere = true
        /// The `fields` of the schema.
        var fields = #"[{"name":"n","type":"INTEGER"}]"#
        var rows: [String] = [#"{"f":[{"v":"1"}]}"#]
        var pageSize = 1000
        var affected: Int?
        var isCached = false
        /// Also in a trial.
        var refusal: Failure?
        /// Only once it runs.
        var failure: Failure?
        /// Questions before it ends. A negative one never does by itself.
        var questions = 0
        var children: [Statement] = []
    }

    struct Call: Sendable, CustomStringConvertible {
        let method: String, path: String, query: [String: String], scopes: Set<String>, headers: [String: String], body: String
        /// `POST jobs`
        var description: String { "\(method) \(path)" }
        private var object: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:] }
        /// `configuration.query.maximumBytesBilled`
        func value(_ keys: String) -> String? {
            var value: Any? = object
            for key in keys.split(separator: ".") { value = (value as? [String: Any])?[String(key)] }
            return (value as? String) ?? (value as? NSNumber).map(\.stringValue)
        }
        var isTrial: Bool { value("dryRun") == "1" || value("configuration.dryRun") == "1" }
    }

    private struct Job { var id: String; var statement: Statement; var location: String; var questions: Int; var isCancelled = false; var parent: String? }

    struct State: Sendable {
        /// Scopes that the login of the user has.
        var granted: Set<String> = [readOnly, full, cloud]
        /// Google gives everything that the login has, whatever it is asked.
        var ignoresScopes = false
        var tellsScopes = true
        /// The answer to a trial of a job by a token that only reads. `nil` is the real one.
        var probe: HTTPResponse?
        var statements: [String: Statement] = [:]
        /// `project.dataset` → region
        var datasets: [String: String] = ["acme.sales": "US"]
        /// `project.dataset.name` → resource
        var tables: [String: String] = [:]
        var routines: [String: String] = [:]
        /// `project.dataset.name` → rows
        var rows: [String: [String]] = [:]
        var pageSize = 1000
        /// Paths that this account cannot read.
        var forbidden: Set<String> = []
        /// Takes the place of the answer, by call. It gets the real one, which already happened.
        var interruptions: [@Sendable (Call, HTTPResponse) throws -> HTTPResponse?] = []
        /// Before the answer.
        var wait: (@Sendable (Call) async -> Void)?
        /// Tokens that stopped working.
        var revoked: Set<String> = []
        var expiresIn = 3599
        var ignoresCancellation = false
    }

    private struct Memory { var state = State(); var calls: [Call] = []; var tokens: [String: Set<String>] = [:]; var jobs: [Job] = []; var number = 0 }
    private let memory: Mutex<Memory>

    init(_ configure: (inout State) -> Void = { _ in }) {
        var state = State()
        configure(&state)
        memory = Mutex(Memory(state: state))
    }

    func change(_ change: (inout State) -> Void) { memory.withLock { change(&$0.state) } }
    /// Without the ones of the login.
    var calls: [Call] { memory.withLock { $0.calls } }
    func calls(_ description: String) -> [Call] { calls.filter { $0.description == description } }
    func forgetCalls() { memory.withLock { $0.calls = [] } }
    var tokens: [String] { memory.withLock { Array($0.tokens.keys) } }
    var jobIDs: [String] { memory.withLock { $0.jobs.map(\.id) } }
    var cancelled: [String] { memory.withLock { $0.jobs.filter(\.isCancelled).map(\.id) } }

    // MARK: Answering

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        await Task.yield()
        if request.url.host() == "oauth2.googleapis.com" { return login(request) }
        guard request.url.host() == "bigquery.googleapis.com", request.url.scheme == "https", request.url.path().hasPrefix("/bigquery/v2/projects/") else {
            throw DBError.connection("unexpected address")
        }
        let parts = request.url.path(percentEncoded: false).dropFirst("/bigquery/v2/projects/".count).split(separator: "/").map(String.init)
        let query = Dictionary((URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
        let (call, response, interruptions, wait) = memory.withLock { memory in
            let scopes = memory.tokens[request.bearerToken ?? ""] ?? []
            let call = Call(method: request.method.rawValue, path: parts.dropFirst().joined(separator: "/"), query: query, scopes: scopes, headers: request.headers, body: String(decoding: request.body ?? Data(), as: UTF8.self))
            memory.calls.append(call)
            let isKnown = !scopes.isEmpty && !memory.state.revoked.contains(request.bearerToken ?? "")
            let response = isKnown ? Self.answer(call, project: parts[0], &memory) : Self.error(401, "authError", "Request had invalid authentication credentials.")
            return (call, response, memory.state.interruptions, memory.state.wait)
        }
        await wait?(call)
        for interruption in interruptions { if let other = try interruption(call, response) { return other } }
        return response
    }

    private func login(_ request: HTTPRequest) -> HTTPResponse {
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: request.body ?? Data(), as: UTF8.self)
        let values = Dictionary((form.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
        return memory.withLock { memory in
            if request.url.path().hasSuffix("tokeninfo") {
                let scopes = memory.tokens[values["access_token"] ?? ""] ?? []
                return memory.state.tellsScopes ? Self.json(["scope": scopes.sorted().joined(separator: " ")]) : Self.json(["error": "invalid_token"], 400)
            }
            let asked = Set((values["scope"] ?? "").split(separator: " ").map(String.init))
            guard memory.state.ignoresScopes || asked.isSubset(of: memory.state.granted) else { return Self.json(["error": "invalid_scope"], 400) }
            let scopes = memory.state.ignoresScopes ? memory.state.granted : asked
            memory.number += 1
            memory.tokens["ya29.secret-\(memory.number)"] = scopes
            var answer: [String: Any] = ["access_token": "ya29.secret-\(memory.number)", "expires_in": memory.state.expiresIn]
            if memory.state.tellsScopes { answer["scope"] = scopes.sorted().joined(separator: " ") }
            return Self.json(answer)
        }
    }

    private static func answer(_ call: Call, project: String, _ memory: inout Memory) -> HTTPResponse {
        let parts = call.path.split(separator: "/").map(String.init), canWrite = !call.scopes.isDisjoint(with: [full, cloud])
        switch (call.method, parts.count, parts.first ?? "") {
        case ("POST", 1, "queries"): return query(call, project, canWrite: canWrite, &memory)
        case ("GET", 2, "queries"): return results(of: parts[1], call, &memory)
        case ("POST", 1, "jobs"):
            guard canWrite else {
                return memory.state.probe ?? error(403, "insufficientPermissions", "Request had insufficient authentication scopes.", details: [["reason": "ACCESS_TOKEN_SCOPE_INSUFFICIENT"]])
            }
            return insert(call, project, &memory)
        case ("GET", 1, "jobs"):
            let children = memory.jobs.filter { $0.parent == call.query["parentJobId"] }.reversed()
            return json(["jobs": children.map { resource($0, project) }])
        case ("GET", 2, "jobs"):
            guard let job = memory.jobs.first(where: { $0.id == parts[1] && $0.location == call.query["location"] }) else { return notFound("Job \(project):\(parts[1])") }
            return json(resource(job, project))
        case ("POST", 3, "jobs"):
            guard canWrite else { return error(403, "insufficientPermissions", "Request had insufficient authentication scopes.") }
            guard let index = memory.jobs.firstIndex(where: { $0.id == parts[1] && $0.location == call.query["location"] }) else { return notFound("Job \(parts[1])") }
            if !memory.state.ignoresCancellation, memory.jobs[index].questions != 0 { (memory.jobs[index].isCancelled, memory.jobs[index].questions) = (true, 0) }
            return json(["job": [:]])
        case ("GET", _, "datasets"): return catalog(parts, call, project, memory.state)
        default: return error(400, "invalid", "unexpected request")
        }
    }

    // MARK: Statements

    private static func text(_ call: Call) -> String { call.value("query") ?? call.value("configuration.query.query") ?? "" }

    /// What stops a statement before it runs, or where it runs.
    private static func find(_ call: Call, _ prefix: String, _ location: String?, _ memory: Memory) -> Result<(Statement, String), Refused> {
        let text = text(call)
        guard call.value(prefix + "useLegacySql") == "0" else { return .failure(Refused(error(400, "invalidQuery", "legacy SQL"))) }
        guard let statement = memory.state.statements[text] else { return .failure(Refused(error(400, "invalidQuery", "Syntax error: Unexpected statement at [1:1]"))) }
        if let refusal = statement.refusal { return .failure(Refused(error(refusal.status, refusal.reason, refusal.message))) }
        let home = statement.location ?? location ?? "US", location = location ?? (statement.isFoundEverywhere ? nil : "US")
        guard location == nil || location == home else { return .failure(Refused(error(404, "notFound", "Not found: Dataset was not found in location \(location ?? "")"))) }
        return .success((statement, home))
    }
    private struct Refused: Error { let response: HTTPResponse; init(_ response: HTTPResponse) { self.response = response } }

    private static func limitProblem(_ statement: Statement, _ limit: String?) -> HTTPResponse? {
        guard let limit = limit.flatMap({ Int64($0) }) else { return error(400, "invalid", "without a limit of bytes") }
        return statement.bytes > limit ? error(400, "bytesBilledLimitExceeded", "Query exceeded limit for bytes billed: \(limit).") : nil
    }

    private static func query(_ call: Call, _ project: String, canWrite: Bool, _ memory: inout Memory) -> HTTPResponse {
        switch find(call, "", call.value("location"), memory) {
        case .failure(let refused): return refused.response
        case .success((let statement, let location)):
            if statement.type != "SELECT", !canWrite { return error(403, "accessDenied", "Access Denied: Project \(project): the token does not allow it.") }
            if call.isTrial {
                var answer: [String: Any] = ["jobReference": ["projectId": project, "location": location], "jobComplete": true, "totalBytesProcessed": String(statement.bytes)]
                answer["statementType"] = statement.type
                return json(answer)
            }
            if let problem = limitProblem(statement, call.value("maximumBytesBilled")) { return problem }
            memory.number += 1
            let id = "job_\(memory.number)"
            add(statement, id, location, &memory)
            return page(of: memory.jobs.count - 1, call.value("maxResults"), nil, project, &memory, withType: true)
        }
    }

    private static func insert(_ call: Call, _ project: String, _ memory: inout Memory) -> HTTPResponse {
        switch find(call, "configuration.query.", call.value("jobReference.location"), memory) {
        case .failure(let refused): return refused.response
        case .success((let statement, let location)):
            if call.isTrial {
                func references(_ names: [String], _ key: String) -> [[String: String]] {
                    names.map { $0.split(separator: ".").map(String.init) }.map { ["projectId": $0[0], "datasetId": $0[1], key: $0.dropFirst(2).joined(separator: ".")] }
                }
                var query: [String: Any] = ["totalBytesProcessed": String(statement.bytes)]
                query["statementType"] = statement.type
                query["totalBytesProcessedAccuracy"] = statement.accuracy
                if !statement.tables.isEmpty { query["referencedTables"] = references(statement.tables, "tableId") }
                if !statement.views.isEmpty { query["referencedLogicalViews"] = references(statement.views, "tableId") }
                if !statement.routines.isEmpty { query["referencedRoutines"] = references(statement.routines, "routineId") }
                return json(["jobReference": ["projectId": project, "location": location], "status": ["state": "DONE"], "statistics": ["query": query, "totalBytesProcessed": String(statement.bytes)]])
            }
            guard let id = call.value("jobReference.jobId") else { return error(400, "invalid", "without the name of the job") }
            if memory.jobs.contains(where: { $0.id == id }) { return error(409, "duplicate", "Already Exists: Job \(project):\(id)") }
            if let problem = limitProblem(statement, call.value("configuration.query.maximumBytesBilled")) { return problem }
            add(statement, id, location, &memory)
            return json(resource(memory.jobs[memory.jobs.count - 1], project))
        }
    }

    private static func add(_ statement: Statement, _ id: String, _ location: String, _ memory: inout Memory) {
        for (index, child) in statement.children.enumerated() {
            memory.jobs.append(Job(id: "script_\(id)_\(index)", statement: child, location: location, questions: 0, parent: id))
        }
        memory.jobs.append(Job(id: id, statement: statement, location: location, questions: statement.questions))
    }

    private static func resource(_ job: Job, _ project: String) -> [String: Any] {
        var status: [String: Any] = ["state": job.questions == 0 ? "DONE" : "RUNNING"]
        if job.isCancelled { status["errorResult"] = ["reason": "stopped", "message": "Job execution was cancelled: User requested cancellation"] } else if job.questions == 0, let failure = job.statement.failure {
            status["errorResult"] = ["reason": failure.reason, "message": failure.message]
        }
        let bytes = String(job.statement.isCached ? 0 : job.statement.bytes)
        var query: [String: Any] = ["totalBytesProcessed": bytes, "totalBytesBilled": bytes, "cacheHit": job.statement.isCached]
        query["statementType"] = job.statement.type
        if let affected = job.statement.affected { query["numDmlAffectedRows"] = String(affected) }
        var statistics: [String: Any] = ["query": query]
        if job.parent != nil { statistics["scriptStatistics"] = ["evaluationKind": job.statement.type == nil ? "EXPRESSION" : "STATEMENT"] }
        return ["jobReference": ["projectId": project, "jobId": job.id, "location": job.location], "status": status, "statistics": statistics]
    }

    private static func results(of id: String, _ call: Call, _ memory: inout Memory) -> HTTPResponse {
        guard let index = memory.jobs.firstIndex(where: { $0.id == id && $0.location == call.query["location"] }) else { return notFound("Job \(id)") }
        return page(of: index, call.query["maxResults"], call.query["pageToken"] ?? call.query["startIndex"], call.path, &memory, withType: false)
    }

    private static func page(of index: Int, _ limit: String?, _ start: String?, _ project: String, _ memory: inout Memory, withType: Bool) -> HTTPResponse {
        let job = memory.jobs[index], statement = job.statement
        var answer: [String: Any] = ["jobReference": ["projectId": "acme", "jobId": job.id, "location": job.location]]
        guard job.questions == 0 else {
            if job.questions > 0 { memory.jobs[index].questions -= 1 }
            answer["jobComplete"] = false
            return json(answer)
        }
        if job.isCancelled { return error(499, "stopped", "Job execution was cancelled: User requested cancellation") }
        if let failure = statement.failure { return error(failure.status, failure.reason, failure.message) }
        answer["jobComplete"] = true
        answer["totalBytesProcessed"] = String(statement.isCached ? 0 : statement.bytes)
        answer["cacheHit"] = statement.isCached
        if withType {
            answer["statementType"] = statement.type
            answer["totalBytesBilled"] = String(statement.bytes)
        }
        if let affected = statement.affected { answer["numDmlAffectedRows"] = String(affected) } else if statement.type == "SELECT" || !statement.children.isEmpty {
            answer["schema"] = ["fields": object(statement.fields)]
            fill(&answer, statement.rows, limit, start, statement.pageSize)
        }
        return json(answer)
    }

    private static func fill(_ answer: inout [String: Any], _ rows: [String], _ limit: String?, _ start: String?, _ pageSize: Int) {
        let start = min(Int(start ?? "") ?? 0, rows.count), end = min(rows.count, start + min(limit.flatMap { Int($0) } ?? pageSize, pageSize))
        answer["totalRows"] = String(rows.count)
        if start < end { answer["rows"] = rows[start..<end].map(object) }
        if end < rows.count { answer["pageToken"] = String(end) }
    }

    // MARK: Catalog

    private static func catalog(_ parts: [String], _ call: Call, _ project: String, _ state: State) -> HTTPResponse {
        let name = ([project] + parts.enumerated().filter { [1, 3].contains($0.offset) }.map(\.element)).joined(separator: ".")
        if state.forbidden.contains(name) { return error(403, "accessDenied", "Access Denied: \(name): Permission denied (or it may not exist).") }
        func list(_ key: String, _ items: [[String: Any]]) -> HTTPResponse {
            let start = Int(call.query["pageToken"] ?? "") ?? 0, end = min(items.count, start + min(state.pageSize, Int(call.query["maxResults"] ?? "") ?? 50))
            var answer: [String: Any] = [:]
            if start < end { answer[key] = Array(items[start..<end]) }
            if end < items.count { answer["nextPageToken"] = String(end) }
            return json(answer)
        }
        switch (parts.count, parts.last ?? "") {
        case (1, _):
            return list("datasets", state.datasets.keys.sorted().map { $0.split(separator: ".").map(String.init) }.filter { $0[0] == project }.map { ["datasetReference": ["projectId": $0[0], "datasetId": $0[1]]] })
        case (2, _): return state.datasets[name].map { json(["location": $0]) } ?? notFound("Dataset \(name)")
        case (3, "tables"):
            guard state.datasets[name] != nil else { return notFound("Dataset \(name)") }
            return list("tables", state.tables.keys.sorted().filter { $0.hasPrefix(name + ".") }.map { path in
                ["tableReference": ["tableId": String(path.dropFirst(name.count + 1))], "type": (object(state.tables[path] ?? "{}") as? [String: Any])?["type"] ?? "TABLE"]
            })
        case (4, _): return (parts[2] == "tables" ? state.tables : state.routines)[name].map { HTTPResponse(status: 200, body: Data($0.utf8)) } ?? notFound("\(parts[2]) \(name)")
        case (5, "data"):
            guard let rows = state.rows[name] else { return error(400, "invalid", "Cannot list a table of type VIEW.") }
            var answer: [String: Any] = [:]
            fill(&answer, rows, call.query["maxResults"], call.query["pageToken"] ?? call.query["startIndex"], state.pageSize)
            return json(answer)
        default: return error(400, "invalid", "unexpected request")
        }
    }

    // MARK: JSON

    private static func object(_ text: String) -> Any { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) ?? NSNull() }
    static func json(_ object: [String: Any], _ status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["content-type": "application/json"], body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
    private static func notFound(_ name: String) -> HTTPResponse { error(404, "notFound", "Not found: \(name)") }
    static func error(_ status: Int, _ reason: String, _ message: String, details: [[String: String]] = []) -> HTTPResponse {
        json(["error": ["code": status, "message": message, "errors": [["reason": reason, "message": message, "domain": "global"]], "details": details] as [String: Any]], status)
    }
}
