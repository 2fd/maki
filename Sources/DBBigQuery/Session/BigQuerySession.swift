import DBCore
import DBNet
import Foundation

/// A session with BigQuery. There is no connection behind it: each call is one or more requests, and they can overlap, so the lists of the app
/// do not wait for a long query.
actor BigQuerySession: DatabaseSession, QueryEstimating {
    nonisolated let engine = Engine.bigquery
    nonisolated let purpose: SessionPurpose
    /// BigQuery has no versions: this is the one of its API.
    let serverInfo = ServerInfo(product: "BigQuery", version: "API v2")
    /// Every query says where its data is.
    let currentDatabase: String? = nil

    nonisolated let desk: QueryDesk
    private var isClosed = false
    /// What `cancel` stops.
    private var statements: [ObjectIdentifier: RunningCall] = [:]
    /// Lists and structures. They are short and free, and stopping a query does not have to leave the sidebar empty.
    private var readings: [ObjectIdentifier: RunningCall] = [:]
    /// By statement. See `BigQuerySession+Browsing`.
    var paidQueries: [String: PaidQuery] = [:]

    static func connect(config: ConnectionConfig, purpose: SessionPurpose, connectTimeout: Duration, exchange: any HTTPExchanging, tokens: GoogleTokens,
                        pace: JobRunner.Pace = .init()) async throws -> BigQuerySession {
        guard case .bigQuery(let place) = config.endpoint, !place.project.isEmpty else { throw DBError.connection("The connection has no project of Google Cloud.") }
        guard case .google(let credentials)? = config.authentication else {
            throw DBError.authentication("BigQuery needs the key of a service account, or the login of gcloud. Choose one in the settings of the connection.")
        }
        let service = BigQueryService(place: place, credentials: credentials, isReadOnly: purpose.isReadOnly, exchange: exchange, tokens: tokens)
        let location = try await withTimeout(connectTimeout, "Google did not answer in time.") { try await Self.location(service) }
        let source = if case .agent = purpose { "agent" } else { "person" }
        let runner = JobRunner(service: service, byteLimit: config.maximumBytesPerQuery, source: source, pace: pace)
        return BigQuerySession(purpose: purpose, desk: QueryDesk(service: service, runner: runner, gate: StatementGate(runner: runner, purpose: purpose, location: location)))
    }

    private init(purpose: SessionPurpose, desk: QueryDesk) {
        self.purpose = purpose
        self.desk = desk
    }

    /// Proves the login and the project, and finds where the queries run if the connection does not say it.
    private static func location(_ service: BigQueryService) async throws -> String? {
        let place = service.place
        guard let dataset = place.dataset else {
            try await service.get(["projects", place.project, "datasets"], ["maxResults": "1"]) { _ in }
            return place.location
        }
        let location = try await service.get(["projects", place.project, "datasets", dataset]) { $0.text("location") }
        return place.location ?? location
    }

    // MARK: State

    var isAlive: Bool { !isClosed }
    var readOnlyGuarantee: ReadOnlyGuarantee { desk.service.guarantee }

    func ping() async throws {
        try await perform(isReading: true) { [desk] _ in _ = try await Self.location(desk.service) }
    }

    func cancel() {
        for call in statements.values { call.stop(.cancelled) }
    }

    /// Waits for BigQuery to say that it stopped what was running, but not for long (ENG-3).
    func close() async {
        isClosed = true
        cancel()
        for call in readings.values { call.stop(.cancelled) }
        let deadline = ContinuousClock.now + desk.runner.pace.patience
        while !(statements.isEmpty && readings.isEmpty), .now < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
        }
    }

    /// Runs `body` in a task of its own, because a job has to be stopped in BigQuery, and that takes requests.
    func perform<Value: Sendable>(isReading: Bool = false, timeout: Duration? = nil, _ body: @escaping @Sendable (RunningCall) async throws -> Value) async throws -> Value {
        guard !isClosed else { throw DBError.connection("The session is closed.") }
        let call = RunningCall { [runner = desk.runner] in runner.cancel($0) }
        if isReading { readings[ObjectIdentifier(call)] = call } else { statements[ObjectIdentifier(call)] = call }
        defer { (statements[ObjectIdentifier(call)], readings[ObjectIdentifier(call)]) = (nil, nil) }
        let work = Task { try await body(call) }
        call.start { work.cancel() }
        // Clocks overflow with the largest durations.
        let clock = timeout.map { min($0, .seconds(31_536_000)) }.map { timeout in
            Task {
                try await Task.sleep(for: timeout)
                call.stop(.timeout)
            }
        }
        defer { clock?.cancel() }
        let outcome = await withTaskCancellationHandler { await work.result } onCancel: { call.stop(.cancelled) }
        do { return try outcome.get() } catch { throw Self.explain(error, of: call, timeout) }
    }

    private static func explain(_ error: any Error, of call: RunningCall, _ timeout: Duration?) -> DBError {
        let error = error as? DBError ?? (error is CancellationError ? .cancelled : .protocolViolation(error.localizedDescription))
        let limit = DBError.timeout("The query took longer than \((timeout ?? .zero).formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .wide).locale(Locale(identifier: "en_US")))) and was stopped.")
        if case .outcomeUnknown = error { return error }
        if let reason = call.reason {
            // What failed after somebody asked to stop, failed because of that.
            return reason == .timeout ? limit : .cancelled
        }
        // The limit of time also goes with the job, and BigQuery can be faster than this Mac.
        if case .server(let failure) = error, failure.code == ServiceFailure.Reason.stopped, timeout != nil, failure.message.lowercased().contains("timed out") { return limit }
        return error
    }

    // MARK: Statements

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        try await perform(timeout: options.timeout) { [desk] call in try await desk.execute(text, options, call) }
    }

    func estimate(_ text: String) async throws -> QueryEstimate {
        try await perform { [desk] _ in try await desk.estimate(text) }
    }

    // MARK: Catalog

    /// The project is the only one.
    func listDatabases() -> [String] { [] }
    func useDatabase(_ name: String) throws { throw DBError.unsupported("In BigQuery, write the dataset before the name of the table.") }
    func listSchemas() async throws -> [String] { try await perform(isReading: true) { [desk] _ in try await desk.datasets() } }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await perform(isReading: true) { [desk] _ in
            if let schema { return try await desk.objects(in: schema) }
            return try await desk.objects()
        }
    }

    func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await perform(isReading: true) { [desk] _ in try await desk.structure(of: object) } }

    // MARK: Editing

    private static let readOnlyTables = DBError.unsupported("The tables of BigQuery cannot be edited here yet. Write a statement such as UPDATE in a query.")

    func preview(_ changes: ChangeSet) throws -> [String] { throw Self.readOnlyTables }
    func apply(_ changes: ChangeSet) throws { throw Self.readOnlyTables }
}
