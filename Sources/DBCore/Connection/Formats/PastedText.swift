import Foundation

/// The pasted text in the ways that the readers of formats need it.
struct PastedText {
    let text: String
    /// Without blanks around. The commented ones are last: see `ConnectionStringLocator.lines`.
    let lines: [Scalars]
    /// Without the commented ones, and with what goes on after a backslash in the same line, as a shell reads it.
    private let shellLines: [Scalars]
    let variables: PastedVariables
    /// The first command of a tool that connects to databases, with the variables set before it in the same line.
    let command: ShellCommand?
    /// What the lines before `command` set. The rest of the variables are of something else, such as the next command.
    let inherited: PastedVariables
    /// What each command of any program sets for itself. It is only for saying that it is there.
    let elsewhere: [PastedVariables]

    init(_ text: String) {
        self.text = text
        lines = ConnectionStringLocator.lines(of: text)
        let live = lines.filter { $0.first != "#" }
        let hasContinuations = live.contains { $0.last == "\\" }
        shellLines = hasContinuations ? ConnectionStringLocator.lines(of: Self.joiningContinuations(text)).filter { $0.first != "#" } : live
        let commands = shellLines.map(ShellCommand.init), first = commands.firstIndex { $0 != nil }
        command = first.flatMap { commands[$0] }

        // The shell gives the ones before a command to it alone, so the ones of a second command never complete the first.
        var shared: [Scalars] = [], before: [Scalars] = [], others: [(command: ShellCommand?, variables: PastedVariables)] = []
        for (index, line) in (first == nil ? live : shellLines).enumerated() {
            if first != nil, let command = commands[index] {
                others.append((command, PastedVariables(command.variables)))
            } else if ShellWords.startsCommand(line) {
                others.append((nil, PastedVariables([line])))
            } else {
                shared.append(line)
                if let first, index < first { before.append(line) }
            }
        }
        inherited = PastedVariables(before)
        elsewhere = others.map(\.variables)
        var variables = PastedVariables(shared)
        // One that `ToolCommand` reads already has its own.
        if let next = others.first, next.command?.isEvident != true { variables.add(next.variables) }
        self.variables = variables
    }

    private static func joiningContinuations(_ text: String) -> String {
        text.replacing("\r\n", with: "\n").replacing("\\\n", with: " ")
    }

    // MARK: Tokens next to an address

    /// `Authorization: Bearer …` of a command that only goes to this server, as in the examples with `curl`. The one of any other stays out.
    /// - Parameter server: as `ConnectionStringLocator.server` gives it.
    func bearerToken(for server: String) -> String? {
        for line in shellLines where Self.bearerToken(in: String(line)) != nil {
            for command in ShellWords.commands(in: line) where Self.isOnlyServer(server, in: command) {
                if let token = Self.bearerToken(in: String(command)) { return token }
            }
        }
        return nil
    }

    /// `authToken: "…"`, next to the address in the code that the guide of Turso gives. Without other servers in the text, it can be anywhere.
    func quotedToken(for server: String) -> String? {
        for scope in [brackets(around: server), text] {
            if let scope, let token = Self.quotedToken(in: scope), Self.isOnlyServer(server, in: scope.scalars) { return token }
        }
        return nil
    }

    /// There is one, for whatever server.
    var hasToken: Bool { Self.bearerToken(in: text) != nil || Self.quotedToken(in: text) != nil }

    private static func isOnlyServer(_ server: String, in text: Scalars) -> Bool {
        let servers = ConnectionStringLocator.servers(in: text)
        return !servers.isEmpty && servers.allSatisfy { $0.server == server }
    }

    private static func bearerToken(in text: String) -> String? {
        value(afterHeader: "authorization:", in: text).flatMap { $0.lowercased().hasPrefix("bearer ") ? $0.dropFirst(7).trimmingCharacters(in: .whitespaces) : nil }
    }

    private static func quotedToken(in text: String) -> String? {
        for name in ["authToken", "auth_token"] {
            guard let range = text.range(of: name, options: .backwards) else { continue }
            let rest = text[range.upperBound...].drop { "\"' \t".contains($0) }
            guard let sign = rest.first, sign == ":" || sign == "=" else { continue }
            let value = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
            guard let quote = value.first, quote == "\"" || quote == "'", let end = value.dropFirst().firstIndex(of: quote) else { continue }
            return String(value[..<end].dropFirst())
        }
        return nil
    }

    /// The object or the call that has the address: `{ url: "…", authToken: "…" }`.
    private func brackets(around server: String) -> String? {
        guard !server.isEmpty, let address = text.range(of: "://" + server, options: .caseInsensitive) else { return nil }
        let bytes = text.utf8
        var start = address.lowerBound, end = address.upperBound, depth = 0
        while depth >= 0 {
            guard start > bytes.startIndex else { return nil }
            start = bytes.index(before: start)
            if "}])".utf8.contains(bytes[start]) { depth += 1 } else if "{[(".utf8.contains(bytes[start]) { depth -= 1 }
        }
        depth = 0
        while end < bytes.endIndex {
            if "{[(".utf8.contains(bytes[end]) { depth += 1 } else if "}])".utf8.contains(bytes[end]) { depth -= 1 }
            guard depth >= 0 else { return String(text[start..<end]) }
            end = bytes.index(after: end)
        }
        return nil
    }

    func hasHeader(_ name: String) -> Bool { Self.value(afterHeader: name + ":", in: text) != nil }

    private static func value(afterHeader name: String, in text: String) -> String? {
        guard let range = text.range(of: name, options: .caseInsensitive) else { return nil }
        let rest = text[range.upperBound...].drop { $0 == " " || $0 == "\t" }
        return String(rest.prefix { !"\"'`\\".contains($0) && !$0.isNewline })
    }
}

/// `NAME=value` in the lines of a `.env` file, a shell or a panel. The last value of each name wins, as in a shell.
struct PastedVariables {
    private(set) var values: [String: String] = [:]
    /// Names in the order of the text.
    private(set) var names: [String] = []
    private var history: [String: (count: Int, last: Int, isChanged: Bool)] = [:]
    private var count = 0

    init(_ lines: [Scalars]) {
        for line in lines { for (name, value) in Self.assignments(in: line) { set(name, value) } }
    }

    init(_ pairs: [(name: String, value: String)]) {
        for (name, value) in pairs { set(name, value) }
    }

    private mutating func set(_ name: String, _ value: String) {
        count += 1
        let old = values.updateValue(value, forKey: name), before = history[name]
        if old == nil { names.append(name) }
        history[name] = ((before?.count ?? 0) + 1, count, before?.isChanged == true || (old != nil && old != value))
    }

    subscript(name: String) -> String? { values[name].flatMap { $0.isEmpty ? nil : $0 } }

    /// A text can have the variables of several servers with the same names, one under the other. False when the secret is of an earlier one:
    /// `HOST=a PASSWORD=x HOST=b`.
    func isSet(_ secret: String, for server: String) -> Bool {
        guard let secret = history[secret], let server = history[server], server.isChanged else { return true }
        return secret.last > server.last || secret.count == server.count
    }

    /// The first of the names that has a value. A prefix is common when a platform sets the variables: `STORAGE_TURSO_DATABASE_URL`.
    func value(endingIn suffixes: String...) -> String? { name(endingIn: suffixes).flatMap { self[$0] } }

    func name(endingIn suffixes: [String]) -> String? {
        for suffix in suffixes {
            if let name = self[suffix] != nil ? suffix : names.first(where: { $0.hasSuffix("_" + suffix) && self[$0] != nil }) { return name }
        }
        return nil
    }

    /// All or none: when one of the names is already here, they are of another server.
    mutating func add(_ other: PastedVariables) {
        let known = Set(names.map { $0.uppercased() })
        guard known.isDisjoint(with: other.names.map { $0.uppercased() }) else { return }
        for name in other.names { set(name, other.values[name] ?? "") }
    }

    /// For the readers of names in any case. The ones that differ only in that are the same.
    func uppercased() -> PastedVariables {
        var result = self
        (result.names, result.values, result.history) = ([], [:], [:])
        for name in names {
            let key = name.uppercased()
            if result.values.updateValue(values[name] ?? "", forKey: key) == nil { result.names.append(key) }
            result.history[key] = history[name]
        }
        return result
    }

    func has(endingIn suffixes: String...) -> Bool { suffixes.contains { suffix in names.contains { $0 == suffix || $0.hasSuffix("_" + suffix) } } }

    // MARK: Lines

    private static func assignments(in line: Scalars) -> [(name: String, value: String)] {
        guard let (name, rest) = assignment(in: line) else { return [] }
        if let first = rest.first, "\"'`".unicodeScalars.contains(first) {
            guard let end = ConnectionStringLocator.closingIndex(of: first, in: rest, from: rest.startIndex + 1) else { return [(name, String(rest))] }
            let value = (name, String(rest[(rest.startIndex + 1)..<end]))
            let next = rest[(end + 1)...].trimmingBlanks()
            return [value] + (next.isEmpty || next.first == "#" ? [] : assignments(inShell: next))
        }
        // `A=1 B=2 command` has two, and `PASSWORD=my pass` has one.
        let words = rest.contains(where: \.isBlank) ? assignments(inShell: line) : []
        let isShell = ["export ", "set ", "$env:"].contains { line.starts(with: $0.unicodeScalars) }
        return words.count > 1 ? words : [(name, String(droppingComment(rest, endsStatement: isShell)))]
    }

    private static func assignments(inShell line: Scalars) -> [(name: String, value: String)] {
        ShellWords(line).words.lazy.filter { !["export", "set"].contains($0) }.prefix { ShellWords.assignment(in: $0) != nil }.compactMap(ShellWords.assignment)
    }

    /// `export NAME=…`, `$env:NAME = …`, `- NAME=…`, `NAME: …`
    private static func assignment(in line: Scalars) -> (name: String, value: Scalars)? {
        var rest = line
        for prefix in ["export ", "set ", "- ", "$env:"] where rest.starts(with: prefix.unicodeScalars) { rest = rest.dropFirst(prefix.unicodeScalars.count).trimmingBlanks() }
        guard let end = rest.firstIndex(where: { !$0.isASCIIAlphanumeric && $0 != "_" }), end > rest.startIndex,
              let sign = rest[end...].firstIndex(where: { !$0.isBlank }), rest[sign] == "=" || rest[sign] == ":" else { return nil }
        return (String(rest[..<end]), rest[(sign + 1)...].trimmingBlanks())
    }

    /// - Parameter endsStatement: a `;` at the end is not part of the value.
    static func droppingComment(_ value: Scalars, endsStatement: Bool = false) -> Scalars {
        let comment = value.indices.first { value[$0] == "#" && $0 > value.startIndex && value[$0 - 1].isBlank }
        var result = value[..<(comment ?? value.endIndex)].trimmingBlanks()
        if endsStatement, result.last == ";" { result.removeLast() }
        return result
    }
}

/// Splits a line as a shell does, without replacing anything: `$(…)` and `$NAME` stay as text, and nothing is ever run.
struct ShellWords {
    private(set) var words: [String] = []
    /// Where the first command ends, with what separates it from the next one.
    private(set) var end = 0
    private static let operators: Set = ["|", "||", "&&", ";", "&", ">", ">>", "<", "<<", "<<<", "2>", "2>&1"]

    /// Stops at the end of the first command.
    init(_ line: Scalars) {
        var word = String.UnicodeScalarView(), isWord = false, isQuoted = false
        var index = line.startIndex
        end = line.endIndex
        func endWord() -> Bool {
            defer { (word, isWord, isQuoted) = (.init(), false, false) }
            guard isWord else { return true }
            let text = String(word)
            guard !isQuoted else { words.append(text); return true }
            guard !Self.operators.contains(text) else { return false }
            let isLast = text.hasSuffix(";")
            words.append(isLast ? String(text.dropLast()) : text)
            return !isLast
        }
        while index < line.endIndex {
            let scalar = line[index]
            if scalar.isBlank {
                guard endWord() else {
                    end = index
                    return
                }
            } else if scalar == "#", !isWord {
                return
            } else if scalar == "\\", index + 1 < line.endIndex {
                index += 1
                word.append(line[index])
                isWord = true
            } else if scalar == "\"" || scalar == "'" {
                (isWord, isQuoted) = (true, true)
                index += 1
                while index < line.endIndex, line[index] != scalar {
                    if scalar == "\"", line[index] == "\\", index + 1 < line.endIndex, "\"\\$`".unicodeScalars.contains(line[index + 1]) {
                        word.append(line[index + 1])
                        index += 2
                    } else if scalar == "\"", let close = Self.endOfSubstitution(at: index, in: line) {
                        word.append(contentsOf: line[index..<close])
                        index = close
                    } else {
                        word.append(line[index])
                        index += 1
                    }
                }
                // `'…';curl` and `"…"&& psql`
                if index + 1 < line.endIndex, ";&|".unicodeScalars.contains(line[index + 1]) {
                    _ = endWord()
                    end = index + 2
                    return
                }
            } else if let close = Self.endOfSubstitution(at: index, in: line) {
                word.append(contentsOf: line[index..<close])
                (isWord, index) = (true, close)
                continue
            } else {
                word.append(scalar)
                isWord = true
            }
            index += 1
        }
        _ = endWord()
    }

    /// Where the `$(…)` or `` `…` `` that starts there ends.
    private static func endOfSubstitution(at start: Int, in line: Scalars) -> Int? {
        if line[start] == "`" { return line[(start + 1)...].firstIndex(of: "`").map { $0 + 1 } }
        guard line[start] == "$", start + 1 < line.endIndex, line[start + 1] == "(" else { return nil }
        var depth = 0
        for index in line[(start + 1)...].indices {
            if line[index] == "(" { depth += 1 } else if line[index] == ")" { depth -= 1 }
            if depth == 0 { return index + 1 }
        }
        return line.endIndex
    }

    /// The commands of a line, which `&&`, `|` or `;` separate.
    static func commands(in line: Scalars) -> [Scalars] {
        var rest = line, commands: [Scalars] = []
        while !rest.isEmpty {
            commands.append(rest[..<ShellWords(rest).end])
            rest = rest[commands[commands.count - 1].endIndex...]
        }
        return commands
    }

    /// `A=1 B=2 command`, where the variables are only for that command. With one of them and no quotes, the rest can also be its value.
    static func startsCommand(_ line: Scalars) -> Bool {
        guard let equals = line.firstIndex(of: "="), equals + 1 < line.endIndex, line[..<equals].allSatisfy({ $0.isASCIIAlphanumeric || $0 == "_" }) else { return false }
        let words = ShellWords(line).words, count = words.prefix { assignment(in: $0) != nil }.count
        return count < words.count && (count > 1 || (count == 1 && "\"'".unicodeScalars.contains(line[equals + 1])))
    }

    static func assignment(in word: String) -> (name: String, value: String)? {
        guard let equals = word.unicodeScalars.firstIndex(of: "="), equals > word.startIndex else { return nil }
        let name = word[..<equals]
        guard name.unicodeScalars.allSatisfy({ $0.isASCIIAlphanumeric || $0 == "_" }), name.unicodeScalars.first?.isASCIIDigit == false else { return nil }
        return (String(name), String(word[word.unicodeScalars.index(after: equals)...]))
    }
}

/// A command of one of the tools of a database, as text.
struct ShellCommand {
    /// Without the commands that come after it.
    let line: Scalars
    /// Without its folder, in lowercase.
    let tool: String
    let words: [String]
    /// Set before the command, for it alone.
    let variables: [(name: String, value: String)]

    /// `nil` for the lines that are something else.
    init?(_ line: Scalars) {
        var rest = line
        // The prompt of the shell.
        if let first = rest.first, "$%>".unicodeScalars.contains(first), rest.count > 1, rest[rest.startIndex + 1].isBlank { rest = rest.dropFirst().trimmingBlanks() }
        guard Self.names.contains(where: { name in rest.count >= name.count && Self.mentions(name, in: rest) }) else { return nil }
        let shell = ShellWords(rest)
        var words = shell.words[...]
        var variables: [(name: String, value: String)] = []
        while let word = words.first {
            if let assignment = ShellWords.assignment(in: word) { variables.append(assignment) } else if !["export", "env", "sudo", "time", "exec"].contains(word) { break }
            words.removeFirst()
        }
        guard let first = words.first, !first.contains(":"), let program = first.split(separator: "/").last.map({ $0.lowercased() }), ToolCommand.tools[program] != nil else { return nil }
        (self.line, tool, self.words, self.variables) = (rest[..<shell.end], program, Array(words.dropFirst()), variables)
    }

    /// "Mongo is a database" is not one: without options, a command has at most the name of the database.
    var isEvident: Bool {
        words.count == 1 || (tool == "sqlite3" && words.first?.contains(where: { $0 == "/" || $0 == "." }) == true)
            || words.contains { ($0.hasPrefix("-") && $0.count > 1) || $0.contains("://") }
    }

    private static let names = ToolCommand.tools.keys.map { Array($0.unicodeScalars) }

    /// Cheap, for the many lines that have no command.
    private static func mentions(_ name: [Unicode.Scalar], in line: Scalars) -> Bool {
        line.indices.contains { line[$0] == name[0] && line[$0...].starts(with: name) }
    }
}
