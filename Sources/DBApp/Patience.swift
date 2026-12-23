/// Waits for `body`, but not longer than `limit`: after that it goes on by itself.
func wait(atMost limit: Duration, for body: @escaping @Sendable () async -> Void) async {
    let (ends, continuation) = AsyncStream.makeStream(of: Void.self)
    Task {
        await body()
        continuation.finish()
    }
    let timer = Task {
        try? await Task.sleep(for: limit)
        continuation.finish()
    }
    for await _ in ends {}
    timer.cancel()
}
