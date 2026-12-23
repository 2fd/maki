import DBCore
import Foundation

extension RedisSession {
    /// Keys deleted with one command.
    private static let deleteBatch = 1000
    /// How many times to save a field of a hash that others change all the time.
    private static let fieldAttempts = 10

    public func mutate(_ mutation: KeyMutation) async throws {
        try await perform { session in
            switch mutation {
            case .setString(let key, let value): try await session.setString(key, value)
            case .setHashField(let key, let field, let value): try await session.setField(key, field, value)
            case .deleteHashField(let key, let field): _ = try await session.change(request("HDEL", key, field))
            case .setTTL(let key, let ttl): try await session.setTTL(key, ttl)
            case .rename(let key, let newKey): try await session.rename(key, to: newKey)
            case .delete(let keys): try await session.delete(keys)
            }
        }
    }

    private func change(_ command: [Data]) async throws -> RESPValue {
        let reply = try await write([command])[0]
        if case .error(let error) = reply { throw error.serverError() }
        return reply
    }

    // MARK: Values

    private func setString(_ key: Data, _ value: Data) async throws {
        // SET replaces a key of any type.
        try await requireType("string", of: key)
        // Without XX, a key that has just expired would come back and never expire.
        switch try await write([request("SET", key, value, "XX", "KEEPTTL")])[0] {
        case .null: throw Self.missing
        // KEEPTTL exists since Redis 6.
        case .error(let error) where error.message.lowercased().contains("syntax"): try await replaceKeepingTTL(key, value)
        case .error(let error): throw error.serverError()
        default: break
        }
    }

    /// The same for older servers. `WATCH` makes the transaction fail if the key or its expiration change in between.
    private func replaceKeepingTTL(_ key: Data, _ value: Data) async throws {
        try requireNoWatch()
        let state = try await write([request("WATCH", key), request("PTTL", key), request("TYPE", key)])
        for case .error(let error) in state { try await unwatch(throwing: error.serverError()) }
        let milliseconds = state[1].integer
        if state[2].text == "none" || milliseconds == -2 { try await unwatch(throwing: Self.missing) }
        if state[2].text != "string" { try await unwatch(throwing: Self.changed) }
        // Zero is a key in its last millisecond, not one that never expires.
        let expiration = milliseconds.flatMap { $0 >= 0 ? request("PX", max(1, $0)) : nil } ?? []
        // XX again: before Redis 6.0.9, a watched key that expires does not stop the transaction.
        if try await commit([request("SET", key, value, "XX") + expiration]).first == .null { throw Self.missing }
    }

    /// Only for a hash that exists: HSET would create another one, with this field alone and without expiration.
    ///
    /// `WATCH` covers the whole key, so a change to any other field also stops the transaction. That is no conflict: everything that
    /// matters here is read again.
    private func setField(_ key: Data, _ field: Data, _ value: Data) async throws {
        try requireNoWatch()
        for _ in 0..<Self.fieldAttempts where try await isFieldSaved(key, field, value) { return }
        throw DBError.conflict("Others change this key all the time, so the field could not be saved. Try again.")
    }

    /// False if the key changed in between and nothing was saved.
    private func isFieldSaved(_ key: Data, _ field: Data, _ value: Data) async throws -> Bool {
        let state = try await write([request("WATCH", key), request("EXISTS", key), request("HPEXPIRETIME", key, "FIELDS", 1, field)])
        if state[1] == .integer(0) { try await unwatch(throwing: Self.missing) }
        let set = request("HSET", key, field, value)
        // HSET removes the expiration of the field, which exists since Redis 7.4 and Valkey 9.
        let expiration = state[2].elements?.first?.integer.flatMap { $0 > 0 ? request("HPEXPIREAT", key, $0, "FIELDS", 1, field) : nil }
        guard case .error(let error) = state[0] else {
            return try await transact([set] + (expiration.map { [$0] } ?? [])) != nil
        }
        // Some proxies have no transactions, and some users may not run them. Then the check that just passed has to do.
        guard error.isCommandUnavailable, expiration == nil else { throw error.serverError() }
        _ = try await change(set)
        return true
    }

    /// A key left watched would stop the next transaction of the user.
    private func unwatch(throwing error: DBError) async throws -> Never {
        _ = try await write([request("UNWATCH")])
        throw error
    }

    private func commit(_ commands: [[Data]]) async throws -> [RESPValue] {
        guard let results = try await transact(commands) else { throw Self.changed }
        return results
    }

    /// Runs the commands in a transaction, so that either all of them happen or none. Returns their replies, or `nil` if a watched key
    /// changed.
    private func transact(_ commands: [[Data]]) async throws -> [RESPValue]? {
        let replies = try await write([request("MULTI")] + commands + [request("EXEC")])
        // A command that cannot be queued makes EXEC fail; its own error says more.
        for case .error(let error) in replies { throw error.serverError() }
        guard let results = replies.last?.elements else { return nil }
        for case .error(let error) in results { throw error.serverError() }
        return results
    }

    private func requireType(_ name: String, of key: Data) async throws {
        guard let current = try await read([request("TYPE", key)])[0].text else { return }
        guard current == name || current == "none" else { throw Self.changed }
    }

    private static let changed = DBError.conflict("The key changed on the server. Nothing was saved.")
    private static let missing = DBError.conflict("The key no longer exists.")

    // MARK: Keys

    private func setTTL(_ key: Data, _ ttl: Duration?) async throws {
        guard let ttl else {
            // Zero both for a key that is gone and for one that never expired.
            if try await change(request("PERSIST", key)) == .integer(0), try await read([request("EXISTS", key)])[0] == .integer(0) {
                throw Self.missing
            }
            return
        }
        let (seconds, attoseconds) = ttl.components
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1000)
        let milliseconds = whole.addingReportingOverflow(attoseconds / 1_000_000_000_000_000)
        guard !overflow, !milliseconds.overflow else { throw DBError.unsupported("The expiration is too far away.") }
        // PEXPIRE with zero or less deletes the key.
        guard milliseconds.partialValue > 0 else { throw DBError.unsupported("The expiration must be in the future.") }
        if try await change(request("PEXPIRE", key, milliseconds.partialValue)) == .integer(0) { throw Self.missing }
    }

    private func rename(_ key: Data, to newKey: Data) async throws {
        guard key != newKey else { return }
        if try await change(request("RENAMENX", key, newKey)) == .integer(0) {
            throw DBError.conflict("Another key already has that name.")
        }
    }

    private func delete(_ keys: [Data]) async throws {
        for start in stride(from: 0, to: keys.count, by: Self.deleteBatch) {
            let batch = Array(keys[start..<min(start + Self.deleteBatch, keys.count)])
            // UNLINK frees the memory in the background; it exists since Redis 4.
            let reply = try await write([request("UNLINK") + batch])[0]
            guard case .error(let error) = reply else { continue }
            guard error.isCommandUnavailable else { throw error.serverError() }
            _ = try await change(request("DEL") + batch)
        }
    }
}
