import DBCore
import Observation

/// Whether the tools that a format needs are on this Mac (DMP-5).
@MainActor @Observable
final class ToolCheck {
    private var answers: [DumpFormat: DumpAvailability] = [:]
    private(set) var isChecking = false

    @ObservationIgnored private let dumps: any DumpProviding
    @ObservationIgnored private var work: Task<Void, Never>?

    init(dumps: any DumpProviding) { self.dumps = dumps }

    /// Asks again: the user may have installed what was missing.
    func start(for formats: [DumpFormat], of config: ConnectionConfig) {
        start(for: formats) { [dumps] in await dumps.availability(of: $0, for: config) }
    }

    /// The same for a restore, which may need another tool than a dump.
    func start(restoring copy: any RestoreCopy, as format: DumpFormat, of config: ConnectionConfig) {
        start(for: [format]) { [dumps] _ in
            // The descriptor is only valid while the copy lives.
            defer { withExtendedLifetime(copy) {} }
            return await dumps.availability(restoring: copy.file, for: config)
        }
    }

    private func start(for formats: [DumpFormat], _ ask: @escaping @Sendable (DumpFormat) async -> DumpAvailability) {
        work?.cancel()
        isChecking = true
        work = Task {
            for format in formats {
                let answer = await ask(format)
                guard !Task.isCancelled else { return }
                answers[format] = answer
            }
            isChecking = false
        }
    }

    /// Waits for the answers.
    func finish() async { await work?.value }

    func stop() { work?.cancel() }

    /// What is missing, and how to get it.
    func problem(with format: DumpFormat) -> String? { if case .unavailable(let reason) = answers[format] { reason } else { nil } }
}
