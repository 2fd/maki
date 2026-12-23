import DBCore
import Foundation

/// Everything that a session does, apart from who may stop it. BigQuery keeps nothing between two requests, so this does not either.
struct QueryDesk: Sendable {
    let service: BigQueryService
    let runner: JobRunner
    let gate: StatementGate

    var place: BigQueryProject { service.place }

    func estimate(_ text: String) async throws -> QueryEstimate {
        try await gate.check(text, looksAtNames: true).estimate(payer: place.payingProject, byteLimit: runner.byteLimit)
    }

    func execute(_ text: String, _ options: ExecuteOptions, _ call: RunningCall) async throws -> [ResultSet] {
        let start = ContinuousClock.now
        return try await run(try await gate.check(text), rows: options.rowLimit, timeout: options.timeout, since: start, call).results
    }

    /// - Returns: The job, whose rows BigQuery keeps for a day.
    func run(_ statement: CheckedStatement, rows limit: Int?, timeout: Duration? = nil, since start: ContinuousClock.Instant = .now,
             _ call: RunningCall) async throws -> (results: [ResultSet], job: JobReference?) {
        let order = JobRunner.Order(text: statement.text, location: statement.location, timeout: timeout, rows: limit), isRead = statement.trial.kind == .read
        do {
            let page = try await gate.purpose.isReadOnly ? runner.read(order, call) : runner.run(order, isRead: isRead, call)
            let type = page.statementType ?? statement.trial.statementType
            if !isRead, let job = page.job, type == "SCRIPT" || type == "CALL" {
                return (await results(ofScript: job, page, limit: limit, since: start), page.job)
            }
            return ([try await result(page, type: type, limit: limit, since: start)], page.job)
        } catch let error as DBError {
            throw error.explained(for: statement.text, place, location: statement.location, byteLimit: runner.byteLimit)
        }
    }

    // MARK: Results

    /// Reads the pages after `first`, up to `limit` rows.
    private func result(_ first: ResultPage, type: String?, limit: Int?, offset: Int = 0, since start: ContinuousClock.Instant) async throws -> ResultSet {
        // BigQuery can also describe the table that a `CREATE TABLE` made, which is no result.
        guard !first.fields.isEmpty, [.read, .unknown].contains(Trial.kind(type)) else {
            let affected = first.affectedRows.map { Int(clamping: $0) }
            let tag = [type?.replacing("_", with: " "), affected.map(String.init)].compactMap(\.self).joined(separator: " ")
            return ResultSet(affectedRows: affected, commandTag: tag.isEmpty ? nil : tag, duration: .now - start, notices: Self.notices(first),
                             bytesRead: first.usage?.bytesRead, bytesBilled: first.usage?.bytesBilled)
        }
        var collector = RowCollector(limit: limit, byteLimit: runner.pace.resultSize), page = first
        while let token = try collector.add(page), let job = first.job {
            page = try await runner.patiently { [collector] in try await runner.results(job, token: token, rows: collector.wanted) }
        }
        return ResultSet(columns: first.fields.map(\.resultColumn), rows: collector.rows, commandTag: "\(type ?? "SELECT") \(collector.rows.count)", duration: .now - start,
                         isTruncated: collector.isTruncated(of: page, from: offset), notices: Self.notices(first) + [collector.notice].compactMap(\.self),
                         bytesRead: first.usage?.bytesRead, bytesBilled: first.usage?.bytesBilled)
    }

    private static func notices(_ page: ResultPage) -> [String] { page.warnings + [page.usage?.notice].compactMap(\.self) }

    private static let shownStatements = 50

    /// One result for each statement. The script ran, so whatever fails here is only told.
    private func results(ofScript job: JobReference, _ last: ResultPage, limit: Int?, since start: ContinuousClock.Instant) async -> [ResultSet] {
        var sets: [ResultSet] = []
        do {
            let statements = try await runner.patiently { try await runner.children(of: job) }
            for statement in statements.prefix(Self.shownStatements) {
                var page = ResultPage(statement)
                if statement.statementType == "SELECT", let child = statement.reference {
                    page = try await runner.patiently { try await runner.results(child, rows: RowCollector(limit: limit, byteLimit: 0).wanted) }
                    // The page does not say what BigQuery charges.
                    (page.job, page.usage) = (child, statement.usage ?? page.usage)
                }
                sets.append(try await result(page, type: statement.statementType, limit: limit, since: start))
            }
            if statements.isEmpty { sets.append(try await result(last, type: "SCRIPT", limit: limit, since: start)) }
            if statements.count > Self.shownStatements { sets[sets.count - 1].notices.append("The script ran more statements. Only \(Self.shownStatements) results are here.") }
        } catch {
            sets.append(ResultSet(commandTag: "SCRIPT", duration: .now - start, notices: ["The script ran, but the app could not read all of its results. \(error.localizedDescription)"]))
        }
        return sets
    }

    /// The rows of a query that already ran.
    func rows(of job: JobReference, from offset: Int, limit: Int) async throws -> ResultSet {
        let start = ContinuousClock.now
        var page = try await runner.patiently { try await runner.results(job, start: offset, rows: RowCollector(limit: limit, byteLimit: 0).wanted) }
        (page.job, page.usage) = (job, nil)
        return try await result(page, type: "SELECT", limit: limit, offset: offset, since: start)
    }

    /// The rows of a table, which BigQuery lists for free. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/tabledata/list
    func freeRows(of table: TableResource, from offset: Int, limit: Int) async throws -> ResultSet {
        let start = ContinuousClock.now
        var collector = RowCollector(limit: limit, byteLimit: runner.pace.resultSize), page: ResultPage, token: String?
        repeat {
            let query = ["maxResults": String(collector.wanted), "startIndex": token == nil && offset > 0 ? String(offset) : nil, "pageToken": token, "formatOptions.useInt64Timestamp": "true"]
            page = try await runner.patiently {
                try await service.get(table.path.tableAddress + ["data"], query, timeout: .seconds(60), limit: JobRunner.pageLimit) { try ResultPage($0, fields: table.fields) }
            }
            token = try collector.add(page)
        } while token != nil
        return ResultSet(columns: table.fields.map(\.resultColumn), rows: collector.rows, duration: .now - start, isTruncated: collector.isFull,
                         notices: [collector.notice].compactMap(\.self))
    }
}
