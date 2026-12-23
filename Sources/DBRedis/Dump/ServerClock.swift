import DBCore
import Foundation

/// The time of the server, in milliseconds since 1970. Expirations are times of its clock, which may differ from the one of this Mac.
struct ServerClock: Sendable {
    private let start: Int64
    private let started = ContinuousClock.now

    static var local: ServerClock { ServerClock(start: Int64(Date.now.timeIntervalSince1970 * 1000)) }

    /// `reply` is the answer to `TIME`: seconds and microseconds.
    init?(_ reply: RESPValue) {
        guard let parts = reply.elements, parts.count == 2, let seconds = parts[0].integer, let microseconds = parts[1].integer,
              (0...1 << 40).contains(seconds), (0..<1_000_000).contains(microseconds) else { return nil }
        self.init(start: seconds * 1000 + microseconds / 1000)
    }

    private init(start: Int64) { self.start = start }

    var now: Int64 {
        let (seconds, attoseconds) = started.duration(to: .now).components
        return start + seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }

    /// When something that lasts this long ends.
    func adding(_ milliseconds: Int64) -> Int64 {
        let (sum, overflow) = now.addingReportingOverflow(milliseconds)
        return overflow ? .max : sum
    }
}
