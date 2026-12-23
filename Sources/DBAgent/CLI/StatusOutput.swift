import DBCore
import Darwin
import Foundation
import Synchronization

/// What the tool says while it works, on the standard error (CLI-3): lines that stay and, during a dump, how it goes.
final class StatusOutput: Sendable {
    private struct State {
        /// The last line of the terminal is about the progress, and the next one takes its place.
        var isOverwriting = false
        var sparse = SparseLines()
    }

    private let descriptor: Int32
    private let isTerminal: Bool
    private let state = Mutex(State())

    init(_ descriptor: Int32, isTerminal: Bool) {
        self.descriptor = descriptor
        self.isTerminal = isTerminal
    }

    /// - Parameter line: already safe for a terminal.
    func say(_ line: String) {
        state.withLock { state in
            write((state.isOverwriting ? Self.erasure : "") + line + "\n")
            state.isOverwriting = false
        }
    }

    /// One line that changes in a terminal. Elsewhere only a few of them, because what reads them keeps all.
    func show(_ line: String) {
        state.withLock { state in
            if isTerminal {
                // A line that does not fit is cut by the terminal: if it took two, only the last one could be erased.
                write(Self.erasure + "\u{1B}[?7l" + line + "\u{1B}[?7h")
                state.isOverwriting = true
            } else if state.sparse.isTime(at: .now) {
                write(line + "\n")
            }
        }
    }

    /// Takes away the line that changes.
    func clear() {
        state.withLock { state in
            if state.isOverwriting { write(Self.erasure) }
            state.isOverwriting = false
        }
    }

    private static let erasure = "\r\u{1B}[2K"

    /// Nobody is left to hear about an error here.
    private func write(_ text: String) { try? Streams.write(text, to: descriptor) }
}

/// Which of many lines are worth keeping: first after some seconds, and then less and less often.
struct SparseLines {
    private static let longest = Duration.seconds(300)
    private var pause = Duration.seconds(10)
    private var next: ContinuousClock.Instant?

    mutating func isTime(at now: ContinuousClock.Instant) -> Bool {
        guard let due = next else {
            next = now + pause
            return false
        }
        guard now >= due else { return false }
        pause = min(pause * 2, Self.longest)
        next = now + pause
        return true
    }
}

extension DumpProgress {
    /// For example `Dumping public.orders: 3 of 12 objects, 1.2 GB`.
    func line(_ verb: String) -> String {
        var parts: [String] = []
        if let totalObjects {
            parts.append("\(completedObjects) of \(totalObjects) objects")
        } else if completedObjects > 0 {
            parts.append(completedObjects == 1 ? "1 object" : "\(completedObjects) objects")
        }
        if let totalBytes, totalBytes > 0 {
            let percent = Int(min(max(Double(bytes) / Double(totalBytes), 0), 1) * 100)
            parts.append("\(Self.size(bytes)) of \(Self.size(totalBytes)) (\(percent)%)")
        } else if bytes > 0 { parts.append(Self.size(bytes)) }
        return TerminalText.escaped([verb, current].compactMap(\.self).joined(separator: " ")) + (parts.isEmpty ? "…" : ": " + parts.joined(separator: ", "))
    }

    private static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US"))) }
}
