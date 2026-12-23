import DBCore
import DBSQLite

/// Copies in SQL. The server has one too (`/dump`), but it is always of everything, and it changes some numbers.
extension LibSQLSession: DumpingSession {
    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard request.format == .sql else { throw DBError.unsupported("This database is copied to an SQL file.") }
        try await findHiddenTables()
        let hidden = hiddenTables, source = SnapshotSource(server: server, dialect: dialect, session: self)
        var dumper = SQLiteScriptDumper(request, from: source, isHidden: { hidden.contains($0.folded) }, to: output, progress: progress)
        do {
            var report = try await dumper.run()
            await source.end()
            if await !source.isOfOneMoment {
                report.warnings.append("The copy may not be of a single moment. The server does not keep a long transaction, and the database may have changed meanwhile, so some rows can be newer than others.")
            }
            return report
        } catch {
            await source.end()
            throw (error as? HranaFailure)?.error ?? error.asDBError
        }
    }
}

/// Reads in one transaction for as long as the server keeps it. After that, it goes on from the last row that it got, in another one, and says so.
private actor SnapshotSource: SQLiteDumpSource {
    private let server: HranaServer
    private let dialect: LibSQLSession.Dialect
    /// For a server without streams, which has no transactions of several requests, and for its limits.
    private let session: LibSQLSession
    private var stream: HranaStream?
    private var snapshots = 0

    var isOfOneMoment: Bool { dialect == .streams && snapshots <= 1 }

    init(server: HranaServer, dialect: LibSQLSession.Dialect, session: LibSQLSession) { (self.server, self.dialect, self.session) = (server, dialect, session) }

    func end() async {
        await stream?.close()
        stream = nil
    }

    private func snapshot() async throws -> HranaStream {
        if let stream, stream.isOpen { return stream }
        let new = HranaStream(server)
        if let error = try await new.pipeline([.execute("BEGIN")], timeout: session.patience.page)[0].error { throw server.error(error) }
        (stream, snapshots) = (new, snapshots + 1)
        return new
    }

    /// - Returns: False if the same can be asked again in a new transaction. These are only reads.
    private func canGoOn(after error: any Error, failures: Int) -> Bool {
        stream = nil
        guard let failure = error as? HranaFailure, failure.error != .cancelled, !Task.isCancelled else { return false }
        return failures < 3 && (failure.kind == .lost || failure.kind == .doubtful)
    }

    func read(_ statements: [String]) async throws -> [ResultSet] {
        guard dialect == .streams else { return try await session.read(statements) }
        var failures = 0
        while true {
            do {
                var reader = StepReader()
                try await reader.read(try await snapshot().cursor(statements.map { HranaStep($0, if: .isInTransaction) } + [Self.mark], timeout: session.patience.page), count: statements.count + 1)
                if let error = reader.steps.lazy.compactMap(\.error).first { throw server.error(error) }
                guard !reader.isTooLarge else { throw DBError.unsupported("The database has too many objects for this app.") }
                guard reader.steps.allSatisfy(\.hasEnded) else { throw StepReader.cut }
                return reader.steps.prefix(statements.count).map { $0.result.resultSet() }
            } catch {
                guard canGoOn(after: error, failures: failures) else { throw error }
                failures += 1
            }
        }
    }

    /// The end of every cursor. It does not run if there is no transaction any more.
    private static let mark = HranaStep("SELECT 1", if: .isInTransaction)

    // MARK: Rows

    private struct Page {
        var rows = 0
        var bytes = 0
        var last: [String]?
        /// It stopped before a row whose text could not be sent.
        var lostText = false
    }

    func rows(of query: SQLiteRowQuery, _ body: SQLiteRowReader) async throws {
        let pages = RowPages(query)
        var last: [String]?, size = PageSize(most: 50_000), failures = 0, keepsBytes = false
        while true {
            let limit = size.rows, start = ContinuousClock.now
            var page = Page()
            page.last = last
            do {
                try await read(pages, limit: limit, keepsBytes: keepsBytes, into: &page, body)
            } catch {
                let gotRows = page.rows > 0
                if let error = error as? DBError, error.isAboutSize, !gotRows, !pages.isWhole, size.shrink() { continue }
                // Without a key, nobody knows where to go on.
                guard canGoOn(after: error, failures: failures), !gotRows || !pages.isWhole else { throw error }
                (last, failures) = (page.last, gotRows ? 0 : failures + 1)
                // Some servers end the answer without a word at a text that is not UTF-8. As bytes, that row can be read.
                keepsBytes = !gotRows
                continue
            }
            if page.lostText {
                guard !pages.isWhole || page.rows == 0 else { throw DBError.unsupported("The rows of \(query.table.printable()) have text that is not UTF-8, and no key to read them again.") }
                (last, keepsBytes) = (page.last, true)
                if pages.isWhole { return try await readWhole(pages, body) }
                continue
            }
            guard !pages.isWhole, page.rows == limit else { return }
            (last, failures) = (page.last, 0)
            keepsBytes = false
            size.adapt(bytes: page.bytes, duration: start.duration(to: .now))
        }
    }

    private func readWhole(_ pages: RowPages, _ body: SQLiteRowReader) async throws {
        var page = Page()
        try await read(pages, limit: 0, keepsBytes: true, into: &page, body)
    }

    private func read(_ pages: RowPages, limit: Int, keepsBytes: Bool, into page: inout Page, _ body: SQLiteRowReader) async throws {
        let sql = pages.sql(after: page.last, limit: limit, keepsBytes: keepsBytes)
        func take(_ row: ResultRow) throws -> Bool {
            let row = try pages.cells.read(row)
            if !keepsBytes, row.mayHaveLostText { page.lostText = true; return false }
            let literals = row.literals
            try body(literals, pages.query.number(of: row))
            page.rows += 1
            page.bytes += literals.reduce(0) { $0 + $1.utf8.count }
            page.last = row.key
            return true
        }
        guard dialect == .streams else {
            for row in try await session.read([sql])[0].rows { guard try take(row) else { return } }
            return
        }
        var cursor = try await snapshot().cursor([HranaStep(sql, if: .isInTransaction), Self.mark], timeout: session.patience.page), ended = 0
        while let entry = try await cursor.next() {
            switch entry {
            // To stop here could cost the transaction, and with it the moment of the copy.
            case .row(let row): if ended == 0, !page.lostText { _ = try take(row) }
            case .end: ended += 1
            case .failure(_, let error), .fatal(let error): throw server.error(error)
            case .start, .begin, .other: break
            }
        }
        guard ended == 2 else { throw StepReader.cut }
    }
}
