import DBCore

/// Stands in for the network connection of a session: it waits, fails and drops as `DemoBehavior` says.
actor DemoLink {
    private let behavior: @Sendable () -> DemoBehavior
    private var waits: [Int: Task<Void, any Error>] = [:]
    private var lastWait = 0
    private(set) var isAlive = true

    init(behavior: @escaping @Sendable () -> DemoBehavior) { self.behavior = behavior }

    /// Returns when the server would have answered.
    func send(_ operation: DemoOperation, timeout: Duration? = nil) async throws {
        guard isAlive else { throw Self.closed }
        let behavior = behavior()
        let delay = behavior.delays[operation] ?? behavior.delay
        if let timeout, timeout < delay {
            try await wait(for: timeout)
            throw DBError.timeout("The server took longer than \(timeout.formatted(.units(allowed: [.minutes, .seconds, .milliseconds]))).")
        }
        try await wait(for: delay)
        guard let failure = behavior.failures[operation] else { return }
        switch failure {
        case .connection, .outcomeUnknown: isAlive = false
        default: break
        }
        throw failure
    }

    /// What the demo was told to say of every statement.
    var estimate: QueryEstimate? { behavior().estimate }

    func cancel() {
        for wait in waits.values { wait.cancel() }
    }

    func close() {
        isAlive = false
        cancel()
    }

    private static let closed = DBError.connection("The connection is closed.")

    private func wait(for delay: Duration) async throws {
        if delay > .zero {
            lastWait += 1
            let id = lastWait
            let wait = Task { try await Task.sleep(for: delay) }
            waits[id] = wait
            defer { waits[id] = nil }
            do {
                try await withTaskCancellationHandler { try await wait.value } onCancel: { wait.cancel() }
            } catch {
                throw isAlive ? DBError.cancelled : Self.closed
            }
        }
        // Another call may have dropped the connection in the meantime.
        guard isAlive else { throw Self.closed }
        guard !Task.isCancelled else { throw DBError.cancelled }
    }
}

/// What the three kinds of demo session have in common.
protocol DemoSession: DatabaseSession {
    nonisolated var link: DemoLink { get }
}

extension DemoSession {
    func cancel() async { await link.cancel() }
    func ping() async throws { try await link.send(.ping) }
    func close() async { await link.close() }
    var isAlive: Bool { get async { await link.isAlive } }
}

extension ResultSet {
    /// Applies the row limit (ENG-5) and invents a duration that is the same on every run.
    func finished(rowLimit: Int? = nil) -> ResultSet {
        var result = self
        if let rowLimit, result.rows.count > max(0, rowLimit) {
            result.rows = Array(result.rows.prefix(max(0, rowLimit)))
            result.documents = result.documents.map { Array($0.prefix(max(0, rowLimit))) }
            result.isTruncated = true
        }
        result.duration = .microseconds(1_840 + 23 * result.rows.count)
        return result
    }
}
