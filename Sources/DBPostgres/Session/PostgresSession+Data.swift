import DBCore
import Foundation

extension PostgresSession {
    private static let builder = SQLBuilder(dialect: .postgres)

    /// Up to this many rows, the exact number is worth the wait.
    private static let exactCountLimit = 1_000_000

    // MARK: Browsing

    /// Without `ORDER BY`, PostgreSQL starts to scan a large table where the scan before stopped, even if that was the page before.
    /// This makes it start at the beginning.
    private static let fixedScanStart = "SET LOCAL synchronize_seqscans = off"

    /// Every page is sorted by a unique key, also after what the user chose, because otherwise pages repeat and skip rows.
    public func browse(_ request: BrowseRequest) async throws -> ResultSet {
        try await perform { session in
            let outline = try await session.outline(for: request)
            let key = outline?.identityColumns ?? []
            let sorted = Set(request.sort.map(\.column))
            var ordered = request
            ordered.sort += key.filter { !sorted.contains($0) }.map { DBCore.SortOrder(column: $0) }
            let text = try Self.builder.browse(ordered, columns: outline?.columns ?? [])
            if !key.isEmpty { return try await session.read(text, rowLimit: request.limit) }

            let settings = session.server.family == .postgres ? [Self.fixedScanStart] : []
            var page = try await session.read(text, rowLimit: request.limit, settings: settings)
            if request.offset > 0 || page.rows.count >= max(1, request.limit) {
                page.notices.append("The order of the rows is not guaranteed, because no unique key was found. Pages may repeat or skip rows.")
            }
            return page
        }
    }

    /// `nil` when the catalog has no answer, which is no reason to hide the rows, unless the statement depends on it.
    private func outline(for request: BrowseRequest) async throws -> ObjectStructure? {
        let isOptional = request.sort.isEmpty && !request.filter.hasConditions
        do {
            return try await outline(of: request.object)
        } catch DBError.server where isOptional, DBError.unsupported where isOptional {
            return nil
        }
    }

    /// Exact, except for a large table without a filter.
    public func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        try await perform { session in
            guard filter == .none else {
                let columns = filter.hasConditions ? try await session.outline(of: object).columns : []
                let text = try Self.builder.count(object, filter: filter, columns: columns)
                return RowCount(value: try await session.number(text), isEstimate: false)
            }
            let estimate = try await session.estimatedRows(of: object) ?? 0
            guard estimate <= Self.exactCountLimit else { return RowCount(value: estimate, isEstimate: true) }
            // The estimate may be missing or old, so the exact count has a limit too.
            let sample = "SELECT 1 FROM \(SQLDialect.postgres.quotedName(of: object)) LIMIT \(Self.exactCountLimit + 1)"
            let counted = try await session.number("SELECT COUNT(*) FROM (\(sample)) AS sample")
            return RowCount(value: counted, isEstimate: counted > Self.exactCountLimit)
        }
    }

    /// Runs a query that may contain text typed by the user in a filter, so read-only sessions protect it like any other.
    /// - Parameter settings: `SET LOCAL` statements for the query. In a transaction of the user they last until it ends.
    private func read(_ text: String, rowLimit: Int, settings: [String] = []) async throws -> ResultSet {
        let results: [StatementResult]
        if purpose.isReadOnly {
            results = try await runReadOnly(text, rowLimit: rowLimit, timeout: nil, settings: settings, isUserText: false).map { [$0] } ?? []
        } else {
            let connection = try await ready()
            // The server runs all the statements of one request in one transaction.
            let request = (settings + [text]).joined(separator: "; ")
            let answers = try await protectingTransaction(on: connection) { try await run(request, on: connection, rowLimit: rowLimit) }
            results = Array(answers.dropFirst(settings.count))
        }
        return await resultSets(results).first ?? ResultSet()
    }

    private func number(_ text: String) async throws -> Int {
        guard case .int(let value)? = try await read(text, rowLimit: 1).rows.first?.first else {
            throw DBError.protocolViolation("The server answered the count with something else.")
        }
        return Int(value)
    }

    // MARK: Editing

    public func preview(_ changes: ChangeSet) async throws -> [String] { try Self.builder.statements(for: changes) }

    public func apply(_ changes: ChangeSet) async throws {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        let statements = try Self.builder.statements(for: changes)
        guard !statements.isEmpty else { return }
        try await perform { try await $0.save(statements) }
    }

    /// All or nothing, and each statement must match exactly one row (DAT-5).
    private func save(_ statements: [String]) async throws {
        let connection = try await ready()
        guard connection.transaction == .idle else {
            throw DBError.unsupported("There is an open transaction. Commit it or roll it back before saving changes.")
        }
        do {
            _ = try await run("BEGIN", on: connection)
            for (index, statement) in statements.enumerated() {
                let affected = try await run(statement, on: connection).first?.affectedRows ?? 0
                guard affected == 1 else {
                    throw DBError.conflict("Change \(index + 1) of \(statements.count) matched \(affected) rows instead of one. Nothing was saved.")
                }
            }
            // The answer to a COMMIT that did not work is `ROLLBACK`.
            guard try await run("COMMIT", on: connection, mayHaveEffects: true).first?.tag == "COMMIT" else {
                throw DBError.conflict("The server rolled back the changes. Nothing was saved.")
            }
        } catch {
            if connection.transaction != .idle { await rollBack(connection) }
            throw error
        }
    }
}

private extension RowFilter {
    var hasConditions: Bool {
        if case .conditions(let conditions, _) = self { conditions.contains(where: \.isEnabled) } else { false }
    }
}
