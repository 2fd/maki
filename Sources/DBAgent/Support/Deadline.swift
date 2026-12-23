struct DeadlineExceeded: Error {}

/// Cancels `body` once `limit` passes and waits for it to end. Whatever it says then counts: only an ending caused by the
/// cancellation becomes `DeadlineExceeded`. By default, the time that the Mac sleeps counts too.
func withDeadline<Value: Sendable>(_ limit: Duration, clock: some Clock<Duration> = .continuous,
                                   _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await withThrowingTaskGroup(of: Value?.self) { group in
        defer { group.cancelAll() }
        group.addTask { try await body() }
        group.addTask {
            try? await Task.sleep(for: limit, clock: clock)
            return nil
        }
        if case .some(.some(let value)) = try await group.next() { return value }
        group.cancelAll()
        do {
            if case .some(.some(let value)) = try await group.next() { return value }
        } catch {
            guard !Task.isCancelled, error.isCancellation else { throw error }
        }
        throw DeadlineExceeded()
    }
}
