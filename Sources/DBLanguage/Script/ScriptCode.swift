/// The code of the file that runs while the file is restored: triggers that are there before the rows of their table, and functions that
/// change data and that something else of the file uses. A dump has both, but nothing of it runs them. In bounded memory.
struct ScriptCode {
    private struct Routine {
        var name: String
        var changesData = false
        var takesArguments = false
        var words: Set<Int> = []
    }

    private struct Use {
        let summary: String
        let line: Int
    }

    /// By the last part of their name. Two functions with the same one count as one.
    private var routines: [Int: Routine] = [:]
    private var words = 0
    /// Anything that can be a function, by the first statement that names it. The file can create the function later.
    private var uses: [Int: Use] = [:]
    private var hasMoreRoutines = false, hasMoreUses = false
    /// The first ones of each table, and of all of them.
    private var triggers: [String: [String]] = [:], all: [String] = []
    /// The rows of one table can be of another one, or it has another name, so any trigger can run for any row.
    private var hasLinks = false
    private var eventTrigger: String?

    /// More than any real database has. Without a limit, a file could fill the memory with names.
    private static let maximum = 50_000, maximumWords = 1_000_000, maximumNames = 3

    // MARK: Triggers

    /// - Parameter table: Without its schema, because nobody can always tell which one it is.
    mutating func addTrigger(_ summary: String, on table: String?) {
        Self.add(summary, to: &all)
        guard let table = table?.lowercased(), triggers.count < Self.maximum || triggers[table] != nil else { return hasLinks = true }
        Self.add(summary, to: &triggers[table, default: []])
    }

    private static func add(_ name: String, to names: inout [String]) { if names.count < maximumNames, !names.contains(name) { names.append(name) } }

    mutating func link() { hasLinks = true }

    /// The ones that run for the rows that the file puts in a table.
    func triggers(on table: String?) -> [String] {
        guard !all.isEmpty else { return [] }
        return hasLinks ? all : table.flatMap { triggers[$0.lowercased()] } ?? []
    }

    mutating func addEventTrigger(_ summary: String) { eventTrigger = eventTrigger ?? summary }

    /// - Returns: The one that runs for a definition that comes now.
    mutating func takeEventTrigger() -> String? {
        defer { eventTrigger = nil }
        return eventTrigger
    }

    // MARK: Functions

    mutating func addRoutine(_ code: RoutineCode, _ name: [String]) {
        guard let last = name.last, let key = StatementNames.key(of: last), routines.count < Self.maximum || routines[key] != nil else { return hasMoreRoutines = true }
        var routine = routines[key] ?? Routine(name: name.joined(separator: "."))
        routine.takesArguments = routine.takesArguments || code.takesArguments
        routine.changesData = routine.changesData || code.changesData || words + code.words.count > Self.maximumWords
        if !routine.changesData {
            words += code.words.count
            routine.words.formUnion(code.words)
        }
        routines[key] = routine
    }

    func hasRoutine(_ name: String) -> Bool { StatementNames.key(of: name).map { routines[$0] != nil } ?? true }

    /// - Parameter isRelation: Whether two parts are the name of a table or view of the file, and so not of a function.
    mutating func use(_ names: StatementNames, _ summary: @autoclosure () -> String, line: Int, isRelation: ([String]) -> Bool) {
        if names.isCut { hasMoreUses = true }
        for key in names.called { use(key, summary(), line) }
        for name in names.mentioned {
            guard let last = name.last else { continue }
            guard let key = StatementNames.key(of: last) else { hasMoreUses = true; continue }
            if routines[key]?.takesArguments == true, !isRelation(name) { use(key, summary(), line) }
        }
    }

    private mutating func use(_ key: Int, _ summary: @autoclosure () -> String, _ line: Int) {
        guard uses[key] == nil else { return }
        guard uses.count < Self.maximum else { return hasMoreUses = true }
        uses[key] = Use(summary: summary(), line: line)
    }

    /// The functions that change data, also through another one.
    private var writers: Set<Int> {
        var users: [Int: [Int]] = [:]
        for (key, routine) in routines {
            for word in routine.words where word != key && routines[word] != nil { users[word, default: []].append(key) }
        }
        var pending = routines.filter(\.value.changesData).map(\.key), found = Set(pending)
        while let key = pending.popLast() {
            for user in users[key] ?? [] where found.insert(user).inserted { pending.append(user) }
        }
        return found
    }

    /// - Returns: Whether the file runs any code that changes data.
    func addWarnings(to warnings: inout ScriptWarnings) -> Bool {
        guard !uses.isEmpty || hasMoreUses else { return false }
        let writers = writers, used = writers.compactMap { key in uses[key].map { (use: $0, name: routines[key]?.name ?? "") } }
        for (use, name) in used.sorted(by: { ($0.use.line, $0.name) < ($1.use.line, $1.name) }) {
            warnings.add("\(use.summary.forDisplay) uses \(name.forDisplay), a function of the file that can change or delete data, so the restore can run it.",
                         about: .changes, line: use.line)
        }
        let isCut = hasMoreRoutines || (hasMoreUses && !writers.isEmpty)
        if isCut {
            warnings.add("The file uses more functions than this app reads, and the restore can run some of the file that change or delete data.",
                         about: .changes, line: nil)
        }
        return isCut || !used.isEmpty
    }
}
