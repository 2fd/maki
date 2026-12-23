import DBCore
import DBSQLite
import Foundation

/// Copies in SQL (DMP-14). Reading them only needs a token with D1 Read, and the database goes on working meanwhile, unlike with the export of D1.
extension D1Session: DumpingSession {
    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard request.format == .sql else { throw DBError.unsupported("D1 is copied to an SQL file.") }
        let before = try await bookmark()
        var dumper = SQLiteScriptDumper(request, from: D1DumpSource(session: self), form: .statements, isHidden: Self.isHidden, to: output, progress: progress)
        var report = try await dumper.run()
        // Every change moves it.
        if try await bookmark() != before || before == nil {
            report.warnings.append("The copy may not be of a single moment. D1 answers each request apart, and the database may have changed between two of them, so some tables can be newer than others.")
        }
        return report
    }

    /// The point in the history of the database (Time Travel). `nil` if D1 does not say it.
    func bookmark() async throws -> String? {
        do {
            return try await perform { [service] in
                try await service.get("time_travel/bookmark") { reader in
                    var bookmark: String?
                    try reader.object { reader, key in if key == "bookmark" { bookmark = try reader.optionalString() } else { try reader.skip() } }
                    return bookmark
                }
            }
        } catch DBError.cancelled {
            throw DBError.cancelled
        } catch {
            return nil
        }
    }
}

private struct D1DumpSource: SQLiteDumpSource {
    let session: D1Session

    func read(_ statements: [String]) async throws -> [ResultSet] {
        try await session.service.waitForRoom()
        return try await session.read(statements)
    }

    func rows(of query: SQLiteRowQuery, _ body: SQLiteRowReader) async throws {
        let pages = RowPages(query)
        guard pages.cells.width <= D1Session.mostColumns else {
            throw DBError.unsupported("\(query.table.printable()) has \(query.columns.count) columns. D1 gives no more than \(D1Session.mostColumns), and an exact copy needs one more.")
        }
        var last: [String]?, size = PageSize(most: 10_000)
        while true {
            let limit = size.rows, start = ContinuousClock.now
            var rows: [ExactCells.Row]
            do {
                rows = try await page(pages, after: last, limit: limit)
            } catch let error as DBError where error.isAboutSize && !pages.isWhole && size.shrink() {
                continue
            }
            if rows.contains(where: \.mayHaveLostText) { rows = try await page(pages, after: last, limit: limit, keepsBytes: true) }
            var bytes = 0
            for row in rows {
                let literals = row.literals
                bytes += literals.reduce(0) { $0 + $1.utf8.count }
                try body(literals, query.number(of: row))
            }
            guard !pages.isWhole, rows.count == limit else { return }
            last = rows.last?.key
            size.adapt(bytes: bytes, duration: start.duration(to: .now))
        }
    }

    private func page(_ pages: RowPages, after last: [String]?, limit: Int, keepsBytes: Bool = false) async throws -> [ExactCells.Row] {
        guard let result = try await read([pages.sql(after: last, limit: limit, keepsBytes: keepsBytes)]).first else { return [] }
        return try result.rows.map(pages.cells.read)
    }
}

// MARK: Restore

extension D1Session {
    /// The file is in memory until it is sent.
    static let largestImport = 256 << 20

    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This connection is read-only.") }
        guard inspection.format == .sql else { throw DBError.unsupported("Only an SQL file can be restored in D1.") }
        if let engine = inspection.engine, engine != .sqlite { throw DBError.unsupported("The file is for \(engine.displayName), not for SQLite.") }
        guard let storage = service.storage else { throw DBError.unsupported("This session cannot send files.") }
        progress(DumpProgress(current: "Reading the file", totalBytes: input.size))
        let contents = try RestoreScript.survey(input)
        guard contents.statements > 0 else { throw DBError.file("The file has no statements to run.") }
        let removals = options.replacesExisting
            ? try await RestorePlan.removals(for: contents, from: self, isHidden: Self.isHidden) { "PRAGMA foreign_key_list(\(SQLiteLiteral.text($0)))" } : []
        let (file, warnings) = try Self.makeImport(of: input, after: removals), warning = try await RestorePlan.warningOfTriggers(for: contents, in: self)
        let before = try await bookmark()

        progress(DumpProgress(current: "D1 is importing the file", totalObjects: contents.relations.count, bytes: input.size, totalBytes: input.size))
        do {
            let ending = try await perform { [service, importPace] in try await D1Import(service: service, storage: storage, pace: importPace).run(file) }
            if ending == .unconfirmed {
                let names = Set(try await catalog.objects().map(\.ref.name.folded))
                guard contents.relations.isSubset(of: names) else { throw DBError.outcomeUnknown("D1 did not say how the import ended, and some tables of the file are not in the database.") }
            }
        } catch DBError.outcomeUnknown(let message) {
            throw DBError.outcomeUnknown(message + (before.map { " To take the database back to how it was before, use Time Travel with the bookmark \($0.printable(limit: 100))." } ?? ""))
        }
        return DumpReport(objects: contents.relations.union(contents.filled.map(\.folded)).count, bytes: input.size, warnings: warnings + (warning.map { [$0] } ?? []))
    }

    /// The file as D1 has to run it, in one piece.
    private static func makeImport(of input: DumpReader, after removals: [String]) throws -> (file: Data, warnings: [String]) {
        var script = try RestoreScript(input), file = Data(), usesParts = false
        func add(_ statement: String) throws {
            file.append(contentsOf: statement.utf8)
            // A comment at the end would hide the semicolon.
            file.append(contentsOf: (statement.contains("--") ? "\n;\n" : ";\n").utf8)
            guard file.count <= largestImport else {
                throw DBError.unsupported("The file has more than \(byteCount(largestImport)), which is the most that this app sends to D1. Use “wrangler d1 execute” with “--file” for it.")
            }
        }
        // Its own ones start over with each transaction. They can only be checked at the end.
        try add("PRAGMA defer_foreign_keys = TRUE")
        for statement in removals { try add(statement) }
        while let statement = try script.next() {
            var parts = [statement.text]
            if case .sequence(let table) = statement.action { parts = RestoreScript.sequence(statement.text, of: table) }
            do {
                if let split = try LongStatement.split(statement.text) {
                    if !usesParts { try add(LongStatement.start) }
                    (usesParts, parts) = (true, split)
                }
            } catch DBError.unsupported(let message) {
                throw DBError.unsupported("Line \(statement.line): \(message) Nothing was changed.")
            }
            for part in parts { try add(part) }
        }
        if usesParts { try add(LongStatement.end) }
        return (file, script.warnings)
    }
}
