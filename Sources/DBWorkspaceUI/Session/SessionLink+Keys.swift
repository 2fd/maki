import DBCore

/// The calls that only Redis and Memcached understand.
extension SessionLink {
    func readKeys<Value: Sendable>(in scope: Scope = .any, _ body: @Sendable (any KeyValueSession) async throws -> Value) async throws -> Value {
        try await read(in: scope) { try await body(Self.keySession($0)) }
    }

    func writeKeys(in scope: Scope, _ mutation: KeyMutation) async throws {
        try await write(in: scope) { try await Self.keySession($0).mutate(mutation) }
    }

    private nonisolated static func keySession(_ session: any DatabaseSession) throws -> any KeyValueSession {
        guard let session = session as? any KeyValueSession else { throw DBError.unsupported("This server does not store keys.") }
        return session
    }
}
