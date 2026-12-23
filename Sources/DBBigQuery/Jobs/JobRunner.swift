import DBCore
import Foundation

/// Runs statements that were already checked, and follows their jobs until the end.
struct JobRunner: Sendable {
    struct Pace: Sendable {
        /// How long BigQuery can hold an answer while the query runs. The query can be stopped sooner: that ends it, and with it the wait.
        var wait = Duration.seconds(2)
        /// Between two questions.
        var pause = Duration.milliseconds(100)
        /// For BigQuery to say that it stopped a job.
        var patience = Duration.seconds(5)
        /// Questions without an answer, one after another, before giving up.
        var tries = 10
        /// Of a job whose request got no answer.
        var searches = 6
        /// Days that BigQuery keeps a result are too many to show it as the present.
        var freshness = Duration.seconds(600)
        /// Bytes of a result.
        var resultSize = 512 << 20
    }

    struct Order: Sendable {
        let text: String
        /// Where the trial said that it would run. It always goes, so that the job runs where it was checked. It does not keep data in its region:
        /// if the organization allows global queries, BigQuery copies to this one what is in others. `CodeInspector` looks for that.
        let location: String
        var timeout: Duration?
        var rows: Int?
    }

    let service: BigQueryService
    /// BigQuery refuses what would read more (BQ-3).
    let byteLimit: Int64
    let source: String
    var pace = Pace()

    private var place: BigQueryProject { service.place }
    private var jobs: [String] { ["projects", place.payingProject, "jobs"] }
    private var defaultDataset: DatasetReference? { place.dataset.map { DatasetReference(projectId: place.project, datasetId: $0) } }

    /// So that whoever pays can tell in the list of jobs which ones are of this app. Google only takes lowercase.
    private static let app = String(AppIdentity.appName.lowercased().map { $0.isASCII && $0.isLetter ? $0 : "-" })
    var labels: [String: String] { ["application": Self.app, "source": source] }
    private var maximumBytes: String { String(max(1, byteLimit)) }

    /// The longest that BigQuery gives to a query is 6 hours. It is always sent, for the job to end even if this app does not.
    private static func limit(_ timeout: Duration?) -> String {
        String(max(1, Int64(min(timeout ?? .seconds(21_600), .seconds(21_600)) / .milliseconds(1))))
    }

    // MARK: Trials

    /// With the token that only reads: BigQuery refuses here what the token cannot do.
    func tryReading(_ text: String, location: String?) async throws -> Trial {
        let request = QueryRequest(query: text, defaultDataset: defaultDataset, location: location, dryRun: true, labels: labels)
        return try await service.ask(["projects", place.payingProject, "queries"], request, as: .reading, read: Trial.init)
    }

    /// With everything that BigQuery knows about the statement.
    func tryRunning(_ text: String, location: String?) async throws -> Trial {
        let configuration = JobRequest.Configuration(query: .init(query: text, defaultDataset: defaultDataset), dryRun: true, labels: labels)
        return try await service.ask(jobs, JobRequest(project: place.payingProject, location: location, configuration: configuration), as: .managing, read: Trial.init)
    }

    // MARK: Running

    /// Runs a query with the token that only reads. BigQuery chooses the name of the job.
    func read(_ order: Order, _ call: RunningCall) async throws -> ResultPage {
        var request = QueryRequest(query: order.text, defaultDataset: defaultDataset, location: order.location)
        request.maxResults = RowCollector(limit: order.rows, byteLimit: 0).wanted
        request.timeoutMs = Int(pace.wait / .milliseconds(1))
        request.jobTimeoutMs = Self.limit(order.timeout)
        request.maximumBytesBilled = maximumBytes
        request.labels = labels
        try call.beginJob()
        var page = try await service.ask(["projects", place.payingProject, "queries"], request, as: .reading, timeout: pace.wait + .seconds(30), limit: Self.pageLimit) { try ResultPage($0) }
        guard let job = page.job else { throw DBError.protocolViolation("BigQuery did not say which job runs the query.") }
        call.jobStarted(job)
        if !page.isComplete {
            let type = page.statementType
            page = try await finish(job, rows: order.rows, call)
            page.statementType = page.statementType ?? type
        }
        try call.endJob()
        page.job = job
        page = try await completed(page, job, needsType: true)
        // The trial said it, and this is what ran.
        guard Trial.kind(page.statementType) == .read else { throw DBError.protocolViolation("BigQuery ran something that it does not call a query. The token of this session cannot change data.") }
        return page
    }

    /// Runs anything, in a job whose name the app makes: it can be stopped and looked for even if the answer gets lost, and BigQuery never runs
    /// two jobs with the same name.
    func run(_ order: Order, isRead: Bool, _ call: RunningCall) async throws -> ResultPage {
        let job = JobReference(project: place.payingProject, id: "\(Self.app)_\(UUID().uuidString.lowercased())", location: order.location)
        let configuration = JobRequest.Configuration(query: .init(query: order.text, defaultDataset: defaultDataset, maximumBytesBilled: maximumBytes),
                                                     jobTimeoutMs: Self.limit(order.timeout), labels: labels)
        try call.beginJob(job)
        do {
            _ = try await service.post(jobs, [:], JobRequest(project: job.project, id: job.id, location: job.location, configuration: configuration), as: .managing) { $0.has("status") }
        } catch let error as DBError where error.leavesDoubts {
            try await find(job, after: error, isRead: isRead)
        }
        var page: ResultPage
        do { page = try await finish(job, rows: order.rows, call) } catch let error as DBError {
            guard !isRead else { throw error }
            page = try await settle(job, after: error, call)
        }
        page.job = job
        if isRead { try call.endJob() }
        return try await completed(page, job, needsType: false)
    }

    /// With what `jobs.getQueryResults` does not say: the type of the statement, and what BigQuery charges for it. The statement ran, so without the
    /// charge its result is still good.
    private func completed(_ page: ResultPage, _ job: JobReference, needsType: Bool) async throws -> ResultPage {
        let lacksType = needsType && page.statementType == nil
        guard lacksType || page.usage?.bytesBilled == nil else { return page }
        var page = page
        do {
            let ended = try await resource(job, timeout: lacksType ? .seconds(30) : .seconds(10))
            page.statementType = page.statementType ?? ended.statementType
            if page.usage?.bytesBilled == nil { page.usage = ended.usage ?? page.usage }
        } catch where !lacksType {}
        return page
    }

    /// The answer to the request for a job got lost. The job says whether the request arrived.
    private func find(_ job: JobReference, after error: DBError, isRead: Bool) async throws {
        for attempt in 0..<pace.searches {
            do {
                _ = try await resource(job)
                return
            } catch let error as DBError where error.isPassing || error.reason == ServiceFailure.Reason.notFound {
                try? await Task.sleep(for: pace.pause * (1 << attempt))
            }
        }
        if isRead { throw DBError.connection(error.localizedDescription) }
        throw DBError.outcomeUnknown("BigQuery did not answer when it got the statement, and it does not have the job “\(job.id)”. The statement most likely did not run, but look at the data before you run it again.")
    }

    /// Waits for the end of a job, and gives its first rows.
    private func finish(_ job: JobReference, rows: Int?, _ call: RunningCall) async throws -> ResultPage {
        var failures = 0
        while true {
            do {
                let page = try await results(job, rows: RowCollector(limit: rows, byteLimit: 0).wanted, wait: pace.wait)
                if page.isComplete { return page }
                failures = 0
            } catch let error as DBError where error.isPassing && failures < pace.tries {
                failures += 1
            }
            if let stopTime = call.stopTime, .now - stopTime > pace.patience { throw DBError.timeout("BigQuery did not say in time that it stopped the job “\(job.id)”.") }
            try? await Task.sleep(for: pace.pause * (1 << min(failures, 6)))
        }
    }

    /// A write did not end well, or it is not known how it ended. Only its job can tell.
    private func settle(_ job: JobReference, after error: DBError, _ call: RunningCall) async throws -> ResultPage {
        guard let resource = try? await resource(job), resource.isDone else {
            throw DBError.outcomeUnknown("It is not known whether the statement ran. BigQuery has it as the job “\(job.id)”: look there, or at the data, before you run it again. \(error.localizedDescription)")
        }
        guard let failure = resource.failure else {
            // It did its work, and only the answer could not be read.
            var page = try ResultPage(Reply(Data("{}".utf8)))
            (page.isComplete, page.affectedRows, page.statementType, page.usage) = (true, resource.affectedRows, resource.statementType, resource.usage)
            page.warnings = ["The statement ran, but its result could not be read. \(error.localizedDescription)"]
            return page
        }
        // A statement alone changes everything or nothing. In a script, the ones that ended before keep their changes.
        if call.reason != nil, failure.reason == ServiceFailure.Reason.stopped, resource.statementType.map({ ["SCRIPT", "CALL"].contains($0) }) ?? true {
            throw DBError.outcomeUnknown("The script was stopped. The statements that ended before keep their changes.")
        }
        throw failure
    }

    // MARK: Jobs

    /// A page of BigQuery has 20 MB at most, and JSON takes more.
    static let pageLimit = 64 << 20

    /// For reads that are free: a long export does not end because of one bad answer.
    func patiently<Value: Sendable>(_ read: @Sendable () async throws -> Value) async throws -> Value {
        for attempt in 0..<3 {
            do { return try await read() } catch let error as DBError where error.isPassing { try await Task.sleep(for: pace.pause * (2 << attempt)) }
        }
        return try await read()
    }

    /// - Parameters:
    ///   - start: The first row, when there is no `token`.
    ///   - wait: For a job that is running.
    func results(_ job: JobReference, token: String? = nil, start: Int = 0, rows: Int, wait: Duration = .zero) async throws -> ResultPage {
        let query = ["location": job.location, "maxResults": String(rows), "pageToken": token, "startIndex": token == nil && start > 0 ? String(start) : nil,
                     "timeoutMs": String(Int(wait / .milliseconds(1))), "formatOptions.useInt64Timestamp": "true"]
        return try await service.get(["projects", job.project, "queries", job.id], query, timeout: wait + .seconds(30), limit: Self.pageLimit) { try ResultPage($0) }
    }

    func resource(_ job: JobReference, timeout: Duration = .seconds(30)) async throws -> JobResource {
        try await service.get(["projects", job.project, "jobs", job.id], ["location": job.location], timeout: timeout, read: JobResource.init)
    }

    /// The statements that a script ran, in order.
    func children(of job: JobReference) async throws -> [JobResource] {
        let query = ["parentJobId": job.id, "projection": "full", "maxResults": "200"]
        return try await service.get(["projects", job.project, "jobs"], query) { $0.objects("jobs").map(JobResource.init) }.filter(\.isStatement).reversed()
    }

    /// Returns at once. BigQuery only takes it with the token that manages, and does what it can: the job says whether it did.
    func cancel(_ job: JobReference) {
        Task {
            for attempt in 0..<pace.searches {
                do {
                    try await service.post(["projects", job.project, "jobs", job.id, "cancel"], ["location": job.location], EmptyRequest(), as: .managing) { _ in }
                    return
                } catch { try? await Task.sleep(for: pace.pause * (1 << attempt)) }
            }
        }
    }
}
