import DBCore
import Foundation

extension PostgresSession {
    public func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        try await perform(timeout: options.timeout) { session in
            let results = if session.purpose.isReadOnly {
                try await session.runReadOnly(text, rowLimit: options.rowLimit, timeout: options.timeout).map { [$0] } ?? []
            } else if options.isAtomic {
                try await session.runAtomically(text, rowLimit: options.rowLimit)
            } else {
                try await session.runInteractive(text, rowLimit: options.rowLimit)
            }
            return await session.resultSets(results)
        }
    }

    /// More rows than any catalog has, in case a server never stops.
    static let ownRowLimit = 1_000_000

    // MARK: Simple protocol

    /// - Parameter isAtomic: The caller started a transaction, and nothing may run outside of it.
    private func runInteractive(_ text: String, rowLimit: Int?, isAtomic: Bool = false) async throws -> [StatementResult] {
        let connection = try await ready()
        let plan = StatementPlan(text, isLexerExact: connection.hasStandardStrings && server.family != .redshift)
        guard !plan.pieces.contains(where: \.isClientCopy) else { throw DBError.unsupported(Self.copyMessage) }
        var results: [StatementResult] = []
        for (index, piece) in plan.pieces.enumerated() {
            // The statement before may have changed the encoding. A text sent whole needs no more than this, because the server
            // converts each message when it arrives. If it fails, so does what follows.
            _ = try? await speakingUTF8(connection)
            guard connection.isOpen else {
                throw DBError.connection("The connection dropped after \(index) of \(plan.pieces.count) statements. The rest did not run.")
            }
            // Cancelling inside a transaction would undo what the user did before in it.
            let canStopEarly = piece.isPlainRead && connection.transaction == .idle
            let request = Request(try FrontendMessage.query(piece.text), rowLimit: rowLimit, canStopEarly: canStopEarly, mayHaveEffects: true)
            let isAlone = connection.transaction == .idle
            var own = try Self.results(of: try await exchange(request, on: connection), text: piece.text, offset: piece.offset)
            if piece.changesSession, isAlone, let pooler = connection.pooler, !own.isEmpty { own[own.count - 1].notices.append(pooler.notice) }
            results += own
            // What follows would be saved at once.
            if isAtomic, connection.transaction != .open {
                throw TransactionEnded()
            }
        }
        return results
    }

    private struct TransactionEnded: Error {}

    /// All or nothing. The server says after each statement whether the transaction is still open, so nothing that ends it goes unnoticed (TX-1).
    private func runAtomically(_ text: String, rowLimit: Int?) async throws -> [StatementResult] {
        let connection = try await ready()
        guard connection.transaction == .idle else { throw DBError.unsupported("There is an open transaction. Commit it or roll it back first.") }
        // Without a doubt about it, each statement goes alone and none can hide another.
        guard StatementPlan(text, isLexerExact: connection.hasStandardStrings && server.family != .redshift).isExact else {
            throw DBError.unsupported("It is not clear how the server reads this text, so it cannot run in a transaction. Nothing was run.")
        }
        do {
            _ = try await run("BEGIN", on: connection)
            guard connection.transaction == .open else { throw DBError.unsupported("The server did not start a transaction, so nothing was run.") }
            let results: [StatementResult]
            do { results = try await runInteractive(text, rowLimit: rowLimit, isAtomic: true) } catch is TransactionEnded {
                throw DBError.outcomeUnknown("A statement ended the transaction, so what ran before it may be saved. The rest did not run.")
            } catch DBError.outcomeUnknown(let message) {
                // Without a COMMIT, the server undoes it when it notices that nobody is there.
                throw DBError.connection("\(message) It was in a transaction that was not saved.")
            }
            // The answer to a COMMIT that did not work is `ROLLBACK`.
            guard try await run("COMMIT", on: connection, mayHaveEffects: true).first?.tag == "COMMIT" else {
                throw DBError.conflict("The server rolled back the transaction. Nothing was saved.")
            }
            return results
        } catch {
            if connection.isOpen, connection.transaction != .idle { await rollBack(connection) }
            throw error
        }
    }

    /// Runs text made by this module. Errors have no position, because the user did not write it.
    func run(_ text: String, on connection: PostgresConnection, rowLimit: Int = PostgresSession.ownRowLimit,
             interruptibility: Interruptibility = .cancelOnServer, mayHaveEffects: Bool = false) async throws -> [StatementResult] {
        let request = Request(try FrontendMessage.query(text), rowLimit: rowLimit, interruptibility: interruptibility, mayHaveEffects: mayHaveEffects)
        return try Self.results(of: try await exchange(request, on: connection))
    }

    /// Runs own reads without putting at risk a transaction that the user left open: without a savepoint, an error or a
    /// cancellation would undo it.
    func protectingTransaction<Value>(on connection: PostgresConnection, _ body: () async throws -> Value) async throws -> Value {
        guard connection.transaction == .open, server.family != .redshift else { return try await body() }
        let name = "database_app_read"
        _ = try await run("SAVEPOINT \(name)", on: connection)
        do {
            let value = try await body()
            _ = try await run("RELEASE SAVEPOINT \(name)", on: connection, interruptibility: .none)
            return value
        } catch {
            if connection.isOpen {
                _ = try? await run("ROLLBACK TO SAVEPOINT \(name); RELEASE SAVEPOINT \(name)", on: connection, interruptibility: .none)
            }
            throw error
        }
    }

    /// - Parameter text: What the positions of the errors refer to, when the user wrote it.
    private static func results(of response: Response, text: String? = nil, offset: Int = 0) throws -> [StatementResult] {
        if let report = response.error, !response.hasClientCopy {
            throw DBError.server(report.error { position in text.flatMap { utf16Offset(ofCharacter: position, in: $0) }.map { offset + $0 } })
        }
        guard !response.hasClientCopy else { throw DBError.unsupported(copyMessage) }
        return response.results
    }

    /// The server counts characters from 1, and a character is a Unicode code point.
    private static func utf16Offset(ofCharacter position: Int, in text: String) -> Int? {
        let scalars = text.unicodeScalars
        guard position > 0, let index = scalars.index(scalars.startIndex, offsetBy: position - 1, limitedBy: scalars.endIndex) else { return nil }
        return index.utf16Offset(in: text)
    }

    // MARK: Read-only

    /// Limits on the server for a read-only statement without a limit of its own, in case this app stops looking.
    private var readOnlyLimit: Duration {
        if case .agent = purpose { .seconds(600) } else { .seconds(3600) }
    }
    /// The limit of this app comes first, so that its message is the one that the user sees.
    private static let serverLimitMargin = Duration.seconds(2)
    private static let rollbackLimit = Duration.seconds(10)

    /// Runs one statement in a read-only transaction that is always rolled back (RO-3). The extended protocol refuses more than
    /// one statement, whatever this app thinks that the text contains. `nil` when the text is empty.
    /// - Parameter settings: More `SET LOCAL` statements for the transaction.
    func runReadOnly(_ text: String, rowLimit: Int?, timeout: Duration?, settings: [String] = [],
                     isUserText: Bool = true) async throws -> StatementResult? {
        let connection = try await ready()
        let plan = StatementPlan(text, isLexerExact: true)
        guard !plan.pieces.isEmpty else { return nil }
        guard plan.pieces.count == 1 else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
        guard !plan.pieces[0].isClientCopy else { throw DBError.unsupported(Self.copyMessage) }

        // PostgreSQL runs a plan without its parallel workers when the client asks for a number of rows. So it is asked for all, and
        // cancelled at the limit: whatever that undoes was going to be rolled back. Without a key there is no way to cancel, and some
        // proxies give one and then ignore the request.
        let canStopEarly = server.family == .postgres && connection.canCancel && !target.ignoresCancelling
        // One row more than the limit tells a complete result from a cut one.
        let maximumRows = canStopEarly ? 0 : rowLimit.map { Int32(clamping: max(0, $0)) }.map { $0 == .max ? 0 : $0 + 1 } ?? 0
        let request = Request(try FrontendMessage.extendedQuery(text, maximumRows: maximumRows), rowLimit: rowLimit, canStopEarly: canStopEarly,
                              mayHaveEffects: isUserText)
        do {
            try await beginReadOnly(on: connection, timeout: timeout, settings: settings)
            let results = try Self.results(of: try await exchange(request, on: connection), text: isUserText ? text : nil)
            await rollBack(connection)
            return results.first
        } catch {
            await rollBack(connection)
            throw error
        }
    }

    /// Checks that the server enforces read-only transactions before the session is handed over.
    func prepareReadOnly(_ connection: PostgresConnection) async throws {
        do {
            try await beginReadOnly(on: connection, timeout: nil)
            await rollBack(connection)
        } catch {
            await rollBack(connection)
            throw error
        }
    }

    /// The settings are local to the transaction (RO-4). Set for the session, a pooler could lose them, or pass them on to the
    /// other users of the server connection.
    private func beginReadOnly(on connection: PostgresConnection, timeout: Duration?, settings: [String] = []) async throws {
        let limit = Self.milliseconds(timeout.map { $0 + Self.serverLimitMargin } ?? readOnlyLimit)
        let statements = ["BEGIN TRANSACTION READ ONLY", "SET LOCAL statement_timeout = \(limit)", "SET LOCAL standard_conforming_strings = on"]
            + settings + ["SHOW transaction_read_only", "SHOW standard_conforming_strings"]
        let results = try await run(statements.joined(separator: "; "), on: connection)
        let shown = results.suffix(2).map { $0.rows.first?.first }
        guard connection.transaction == .open, results.count == statements.count, shown == [.text("on"), .text("on")] else {
            throw DBError.unsupported("The server does not enforce read-only transactions, so nothing was run.")
        }
    }

    /// Ends a transaction that this module started. Never throws: a connection that cannot leave it is closed.
    func rollBack(_ connection: PostgresConnection) async {
        let limit = Watchdog(Self.rollbackLimit, closing: connection.stream)
        defer { withExtendedLifetime(limit) {} }
        for _ in 0..<2 where connection.isOpen {
            if (try? await run("ROLLBACK", on: connection, interruptibility: .none)) != nil, connection.transaction == .idle { return }
        }
        connection.abandonTransaction()
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(min(max(1, duration / .milliseconds(1)), Double(Int32.max)))
    }

    // MARK: Types

    /// Names the types and reads the values whose type was not known when they arrived.
    func resultSets(_ results: [StatementResult]) async -> [ResultSet] {
        let arrived = types
        await learnTypes(results.flatMap { $0.fields ?? [] }.map(\.typeOID))
        var sets = results.map { result in
            let fields = result.fields ?? []
            var rows = result.rows
            for (column, field) in fields.enumerated() where !field.isBinary && arrived[field.typeOID] == nil {
                guard let reading = types[field.typeOID]?.reading, reading != .text else { continue }
                for row in rows.indices {
                    if case .text(let text) = rows[row][column] { rows[row][column] = reading.value(from: Array(text.utf8)[...]) }
                }
            }
            return ResultSet(columns: fields.map(types.column), rows: rows, affectedRows: result.affectedRows, commandTag: result.tag,
                             duration: result.duration, isTruncated: result.isTruncated, notices: result.notices)
        }
        if !sets.isEmpty {
            sets[0].notices.insert(contentsOf: pendingNotices, at: 0)
            pendingNotices = []
        }
        return sets
    }

    /// Looks up types that are not built in. Without an answer their values stay as text, which is no reason to lose a result.
    func learnTypes(_ oids: [UInt32]) async {
        for _ in 0..<8 {
            let missing = types.missing(oids)
            guard !missing.isEmpty else { return }
            // Its catalog lacks the columns, and it has no types of its own.
            guard server.family != .redshift else { return types.learn([], asked: missing) }
            guard let connection, connection.isOpen, connection.transaction != .failed else { return }
            let limit = Watchdog(.seconds(30), closing: connection.stream)
            defer { withExtendedLifetime(limit) {} }
            let rows = try? await protectingTransaction(on: connection) {
                try await run(TypeCatalog.lookupQuery(missing), on: connection, interruptibility: .none)
            }
            guard let rows else { return }
            types.learn(rows.flatMap(\.rows).map(CatalogRow.init), asked: missing)
        }
    }
}
