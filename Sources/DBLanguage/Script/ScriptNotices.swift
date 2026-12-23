/// Sentences about lines of a script. The same sentence about several lines is one notice.
struct ScriptNotices {
    private struct Notice {
        let text: String
        /// The first ones. Empty for a sentence about the whole file.
        var lines: [Int]
        var count = 1
        var lastLine: Int?
    }

    /// A file can have as many names as it wants, but nobody reads more than this.
    private static let maximum = 100, maximumLines = 3

    private var notices: [Notice] = []
    private var indexes: [String: Int] = [:]
    private var omitted = 0
    /// What the ones that do not fit are.
    var subject = "like these"

    mutating func add(_ text: String, line: Int?) {
        guard let index = indexes[text] else {
            guard notices.count < Self.maximum else { return omitted += 1 }
            indexes[text] = notices.count
            return notices.append(Notice(text: text, lines: line.map { [$0] } ?? [], lastLine: line))
        }
        guard let line, notices[index].lastLine != line else { return }
        notices[index].lastLine = line
        notices[index].count += 1
        if notices[index].lines.count < Self.maximumLines { notices[index].lines.append(line) }
    }

    /// `Line 3: …` or `Lines 3, 5, 8 and 120 more: …`
    var texts: [String] {
        notices.map { notice in
            var places = notice.lines.map(String.init)
            if notice.count > places.count, !places.isEmpty { places.append("\(notice.count - places.count) more") }
            guard let last = places.popLast() else { return notice.text }
            guard !places.isEmpty else { return "Line \(last): \(notice.text)" }
            return "Lines \(places.joined(separator: ", ")) and \(last): \(notice.text)"
        } + (omitted > 0 ? ["There are \(omitted) more warnings \(subject)."] : [])
    }
}

/// The notices of a file by topic. Each topic has a limit of its own, so a file cannot hide what matters behind what does not.
struct ScriptWarnings {
    /// The worst first.
    enum Topic: Int, CaseIterable {
        case users, settings, files, servers, languages
        /// The server can read the file in another way than this app, so there may be more than what the warnings say.
        case reading
        case databases
        /// What is not in the database after the restore.
        case losses
        case deletions, addedRows, changes, transaction
        /// Queries, functions and blocks of code.
        case code
        case unusual

        fileprivate var subject: String {
            switch self {
            case .users: "about the users of the server"
            case .settings: "about the settings of the server"
            case .files: "about files of the server"
            case .servers: "about other servers"
            case .languages: "about code that can do anything on the server"
            case .reading: "about how the server reads the file"
            case .databases: "about other databases"
            case .losses, .deletions: "about what the file deletes"
            case .addedRows: "about rows"
            case .changes: "about changes in tables that exist"
            case .transaction: "about statements that do not work inside a transaction"
            case .code: "about queries and code"
            case .unusual: "like these"
            }
        }
    }

    /// Whoever asks to approve a restore shows this many. When there are more, the first ones have some of each topic.
    private static let glance = 50, samples = 3

    private var topics: [ScriptNotices] = Topic.allCases.map { topic in
        var notices = ScriptNotices()
        notices.subject = topic.subject
        return notices
    }

    mutating func add(_ text: String, about topic: Topic, line: Int?) { topics[topic.rawValue].add(text, line: line) }

    /// Joins the ones of each reading of the same file.
    static func texts(of readings: [ScriptWarnings]) -> [String] {
        let topics = Topic.allCases.map { topic in
            readings.reduce(into: [String]()) { texts, reading in texts.addMissing(reading.topics[topic.rawValue].texts) }
        }
        let all = topics.flatMap(\.self)
        guard all.count > glance else { return all }
        return topics.dropLast().flatMap { $0.prefix(samples) } + topics.dropLast().flatMap { $0.dropFirst(samples) } + (topics.last ?? [])
    }
}

extension [String] {
    mutating func addMissing(_ others: [String]) {
        let known = Set(self)
        append(contentsOf: others.filter { !known.contains($0) })
    }
}
