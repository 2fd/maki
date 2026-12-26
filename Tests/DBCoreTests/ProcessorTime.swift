import Foundation

/// How long the thread worked, and not how long it waited for its turn: other programs do not count.
func processorTime(of work: () throws -> Void) rethrows -> Duration {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    try work()
    return .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
}

/// How the cost of some work grows with the length of its text. A limit in seconds would also depend on the Mac: with others at work, the same instructions
/// take several times longer.
enum Growth {
    /// With 8 times the text, a cost in proportion to the length is 8 times as large, and one in proportion to its square, 64.
    static let limit = 24.0

    /// The cost with 60 KB of `piece`, divided by the one with an eighth of them.
    static func of(_ prefix: String, _ piece: String, _ work: (String) -> Void) -> Double {
        func cost(_ bytes: Int) -> Double {
            let text = prefix + String(repeating: piece, count: bytes / piece.utf8.count)
            return processorTime { work(text) } / .nanoseconds(1)
        }
        var growth = Double.infinity
        // What else the Mac does adds time to one measure or to another. What the work itself costs is there every time.
        for _ in 0..<5 where growth > limit { growth = min(growth, cost(60_000) / max((0..<3).map { _ in cost(7_500) }.min() ?? 0, 1)) }
        return growth
    }
}
