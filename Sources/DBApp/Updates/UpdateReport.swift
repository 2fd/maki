import Foundation

/// How the process that replaces the app, which has no windows, tells the next one why it did not.
struct UpdateReport: Sendable {
    let file: URL

    init(folder: URL) { file = folder.appending(path: "update-problem.txt", directoryHint: .notDirectory) }

    func write(_ problem: String) { try? Data(problem.utf8).write(to: file) }

    /// Only once.
    func take() -> String? {
        guard let input = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        // Any program of the user can write there, so it is only a text, and a short one.
        let text = String(decoding: (try? input.read(upToCount: 1_000)) ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
