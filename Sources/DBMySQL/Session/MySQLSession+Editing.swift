import DBCore

extension MySQLSession {
    public func preview(_ changes: ChangeSet) async throws -> [String] {
        try SQLBuilder(dialect: .mysql).statements(for: changes)
    }

    /// Runs the statements of `preview` in one transaction (DAT-4, DAT-5).
    public func apply(_ changes: ChangeSet) async throws {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        let statements = try SQLBuilder(dialect: .mysql).statements(for: changes)
        guard !statements.isEmpty else { return }
        try await exclusively {
            try await ensureConnected()
            try await refuseOpenTransaction()
            for (index, sql) in statements.enumerated() { try checkSize(of: sql, named: "Change \(index + 1) of \(statements.count)") }
            try checkCancellation()
            try await inStrictMode { isStrict in try await save(statements, isStrict: isStrict) }
        }
    }

    private func save(_ statements: [String], isStrict: Bool) async throws {
        _ = try await send("START TRANSACTION", .protected)
        do {
            for (index, sql) in statements.enumerated() {
                let position = "Change \(index + 1) of \(statements.count)"
                do {
                    let result = try await send(sql, .user(isRead: false)).first
                    let affected = result?.affectedRows ?? 0
                    guard affected == 1 else {
                        throw DBError.conflict("\(position) matched \(affected) rows instead of one: the row changed or was deleted meanwhile.")
                    }
                    if !isStrict, let result, result.warningCount > 0 { try await refuseAlteredValue() }
                } catch DBError.server(var error) {
                    error.detail = position
                    throw DBError.server(error)
                }
            }
            try await commit()
        } catch {
            let isUndone = await rollBack()
            guard isUndone else { throw Self.addingToMessage(of: error, "The table has no transactions, so the changes before it were kept.") }
            throw error
        }
    }

    // MARK: Strict mode

    /// Without strict mode, the server stores 999.99 when 123456 does not fit, and only warns: what is saved would not be what the
    /// user reviewed. `body` gets `false` when the server does not let the session choose its mode.
    private func inStrictMode(_ body: (Bool) async throws -> Void) async throws {
        var replaced: String?
        var isStrict = false
        do {
            if let mode = try await send("SELECT @@sql_mode", .protected).first?.rows.first?.first?.text {
                if !SQLMode.isStrict(mode) {
                    try await setMode(SQLMode.strict(mode))
                    replaced = mode
                }
                isStrict = true
            }
        } catch DBError.server {
            // A proxy without this variable. The warnings have to do.
        } catch {
            link.close() // Nobody knows which mode is in use.
            throw error
        }

        let outcome: Result<Void, any Error>
        do { outcome = .success(try await body(isStrict)) } catch { outcome = .failure(error) }
        // The statements of the user keep the mode of the server. The changes are saved or undone already, so a problem here only
        // costs the connection.
        if let replaced, link.isOpen {
            do { try await setMode(replaced) } catch { link.close() }
        }
        try outcome.get()
    }

    private func setMode(_ mode: String) async throws {
        _ = try await send("SET SESSION sql_mode = \(try SQLDialect.mysql.textLiteral(mode))", .protected)
    }

    /// Finds out from the warnings of the last statement whether strict mode would have refused it.
    private func refuseAlteredValue() async throws {
        let warning = try await rows("SHOW WARNINGS").first { row in
            // Notes tell of harmless changes, such as the decimals that do not fit being rounded.
            row.count == 3 && row[0].text == "Warning" && ServerErrorCode.alteredValue.contains(row[1].text ?? "")
        }
        if let warning { throw DBError.server(ServerError(message: warning[2].text ?? "", code: warning[1].text)) }
    }

    /// Starting a transaction would silently commit the one that the user left open.
    private func refuseOpenTransaction() async throws {
        guard await link.status.contains(.inTransaction) else { return }
        // An error does not carry the status, and some roll the transaction back: ask again.
        _ = try await send("DO 0", .introspection)
        guard await link.status.contains(.inTransaction) else { return }
        throw DBError.unsupported("This session has an open transaction. Commit it or roll it back before saving changes.")
    }

    /// Not cancellable: once it is sent, only its answer says whether the changes were saved.
    private func commit() async throws {
        do {
            try checkCancellation()
            _ = try await send("COMMIT", .protected, timeout: .seconds(600))
        } catch let error as DBError {
            guard !link.isOpen, error != .cancelled else { throw error }
            throw DBError.outcomeUnknown("The connection was lost while saving, so the changes may have been saved or not. \(error.localizedDescription)")
        }
    }

    private static func addingToMessage(of error: any Error, _ note: String) -> any Error {
        switch error {
        case DBError.conflict(let message): return DBError.conflict("\(message) \(note)")
        case DBError.server(var error):
            error.message += " \(note)"
            return DBError.server(error)
        case DBError.cancelled: return DBError.conflict("Saving was cancelled. \(note)")
        default: return error
        }
    }
}
