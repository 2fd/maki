import DBCore
import Foundation

// Tables are listed for free. Everything else is a query that costs money: a view, a filter, an order, and to count any of them (BQ-5).

/// A query that the app wrote for the user, and what the user knows about its cost.
struct PaidQuery: Sendable {
    /// What the user was told that it reads.
    var scan: QueryEstimate.Scan
    /// And why nobody knows what it costs.
    var concerns: Set<String>
    var offerDate = ContinuousClock.now
    /// The last one that ran. Its rows are free, so that the pages of a view cost one query and not one each.
    var job: JobReference?
    var date: ContinuousClock.Instant?

    /// Tables grow, so a bit more is the same query. Twice as much is not, and neither is one that nobody can put a limit to any more.
    func covers(_ other: QueryEstimate) -> Bool {
        guard concerns.isSuperset(of: other.concerns) else { return false }
        return switch (scan, other.scan) {
        case (.unknown, _): true
        case (.atMost(let known), .atMost(let bytes)), (.atLeast(let known), .atMost(let bytes)), (.atLeast(let known), .atLeast(let bytes)):
            bytes / 2 <= known
        case (.atMost, .atLeast), (_, .unknown): false
        }
    }
}

private extension QueryEstimate {
    var concerns: Set<String> { Set(warnings.filter { $0.severity != .info }.map(\.message)) }
}

extension BigQuerySession {
    /// The first time that rows cost money, it throws what they cost, and runs nothing. Asking for the same again is how the user says yes.
    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        guard request.limit > 0, request.offset >= 0 else { throw DBError.unsupported("The page has no rows.") }
        let start = ContinuousClock.now
        return try await perform { [self, desk] call in
            let table = try await desk.service.table(desk.path(of: request.object))
            let isFiltered = request.filter.isActive
            if table.hasFreeRows, !isFiltered, request.sort.isEmpty { return try await desk.freeRows(of: table, from: request.offset, limit: request.limit) }
            var whole = request
            // All the rows in one job, whose pages are free. A limit would not make it cheaper.
            (whole.offset, whole.limit) = (0, .max)
            whole.object.schema = "\(table.path.project).\(table.path.dataset)"
            let query = try SQLBuilder(dialect: .bigquery).browse(whole, columns: table.fields.map(\.columnInfo))
            let subject = table.isView ? "A view" : table.isExternal ? "A table that is not in BigQuery" : isFiltered ? "A filter" : "An order"
            return try await rowsOfPaidQuery(query, subject, offset: request.offset, limit: request.limit, since: start, call)
        }
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        let start = ContinuousClock.now
        return try await perform { [self, desk] call in
            let table = try await desk.service.table(desk.path(of: object), withSize: true)
            if table.hasFreeRows, !filter.isActive, let rows = table.rows {
                let (count, isTooLarge) = rows.addingReportingOverflow(table.rowsArriving ?? 0)
                return RowCount(value: isTooLarge ? .max : Int(count), isEstimate: table.rowsArriving != nil)
            }
            let whole = ObjectRef(schema: "\(table.path.project).\(table.path.dataset)", name: table.path.name)
            let query = try SQLBuilder(dialect: .bigquery).count(whole, filter: filter, columns: table.fields.map(\.columnInfo))
            guard case .int(let value)? = try await rowsOfPaidQuery(query, "Counting these rows", offset: 0, limit: 1, since: start, call).rows.first?.first else { throw CellReader.malformed }
            return RowCount(value: Int(clamping: value), isEstimate: false)
        }
    }

    /// - Parameter start: When the user asked, before anything that can wait for the network.
    private func rowsOfPaidQuery(_ query: String, _ subject: String, offset: Int, limit: Int, since start: ContinuousClock.Instant, _ call: RunningCall) async throws -> ResultSet {
        guard purpose.isInteractive else { throw DBError.unsupported("\(subject) needs a query, which costs money. Send the query itself.") }
        if offset > 0, let known = paidQueries[query], let job = known.job, let date = known.date, .now - date < desk.runner.pace.freshness {
            return try await desk.rows(of: job, from: offset, limit: limit)
        }
        let statement = try await desk.gate.check(query, looksAtNames: true)
        let estimate = statement.estimate(payer: desk.place.payingProject, byteLimit: desk.runner.byteLimit)
        // An offer made since then answered another call, so nobody has seen it when they asked for this one.
        guard let known = paidQueries[query], known.offerDate < start, known.covers(estimate) else {
            if paidQueries.count >= 100 { paidQueries = [:] }
            paidQueries[query] = PaidQuery(scan: estimate.scan, concerns: estimate.concerns)
            throw DBError.unsupported((["\(subject) needs a query, and BigQuery charges for it. \(estimate.summary)"] + estimate.warnings.map(\.message) + [DBError.nothingRanYet]).joined(separator: " "))
        }
        let isFirstPage = offset == 0
        let (results, job) = try await desk.run(statement, rows: isFirstPage ? limit : 0, call)
        paidQueries[query] = PaidQuery(scan: known.scan, concerns: known.concerns, offerDate: known.offerDate, job: job, date: .now)
        if isFirstPage, let result = results.first { return result }
        guard let job else { throw CellReader.malformed }
        return try await desk.rows(of: job, from: offset, limit: limit)
    }
}

private extension RowFilter {
    var isActive: Bool {
        switch self {
        case .none: false
        case .conditions(let conditions, _): conditions.contains(where: \.isEnabled)
        case .raw(let text): !text.allSatisfy(\.isWhitespace)
        }
    }
}

private extension SessionPurpose {
    var isInteractive: Bool { if case .interactive = self { true } else { false } }
}
