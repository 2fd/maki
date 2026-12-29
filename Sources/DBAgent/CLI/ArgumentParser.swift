import DBCore

struct UsageError: Error, Hashable {
    var message: String
    /// The command whose help explains the mistake.
    var command: CommandName?
    /// The format that the user chose, if it was read before the mistake.
    var format: OutputFormat?
}

/// Reads the arguments of the command line. Options may go before or after the rest, but always after the command.
///
/// Messages never repeat an argument that may be a connection string (CON-9).
struct ArgumentParser {
    private enum Option: String, CaseIterable {
        case reason, database, limit, timeout, format, file, output, table, force, dir
        case structureOnly = "structure-only", dataOnly = "data-only", replaceExisting = "replace-existing", keepOwnership = "keep-ownership"
        case noTransaction = "no-transaction"

        var name: String { "--" + rawValue }
        var takesValue: Bool {
            switch self {
            case .force, .structureOnly, .dataOnly, .replaceExisting, .keepOwnership, .noTransaction: false
            default: true
            }
        }
    }

    private let command: CommandName
    private var positionals: [String] = []
    private var values: [Option: String] = [:]
    /// The only option that can be there several times.
    private var tables: [String] = []
    private var flags: Set<Option> = []

    private init(_ command: CommandName) { self.command = command }

    static func parse(_ arguments: [String]) throws(UsageError) -> Invocation {
        guard let first = arguments.first else { throw UsageError(message: "There is no command. \(commandList)") }
        switch first {
        case "-h", "--help": return Invocation(action: .help(nil))
        case "--version": return Invocation(action: .version)
        case "help":
            guard arguments.count > 1 else { return Invocation(action: .help(nil)) }
            guard let command = CommandName(rawValue: arguments[1]) else { throw unknownCommand(arguments[1]) }
            return Invocation(action: .help(command))
        default:
            guard let command = CommandName(rawValue: first) else { throw unknownCommand(first) }
            var parser = ArgumentParser(command)
            do { return try parser.invocation(arguments.dropFirst()) } catch {
                throw UsageError(message: error.message, command: command, format: parser.values[.format].flatMap(OutputFormat.init))
            }
        }
    }

    // MARK: Splitting

    /// Returns `false` when the user asks for help instead.
    private mutating func split(_ arguments: ArraySlice<String>) throws(UsageError) -> Bool {
        var rest = arguments
        var onlyPositionals = false
        while let argument = rest.popFirst() {
            if onlyPositionals || !Self.looksLikeOption(argument) {
                positionals.append(argument)
                continue
            }
            if argument == "--" {
                onlyPositionals = true
                continue
            }
            if argument == "-h" || argument == "--help" { return false }

            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let option = try option(named: String(parts[0]))
            guard values[option] == nil, !flags.contains(option) else { throw UsageError(message: "“\(option.name)” is there twice.") }
            guard option.takesValue else {
                guard parts.count == 1 else { throw UsageError(message: "“\(option.name)” takes no value.") }
                flags.insert(option)
                continue
            }
            var value = parts.count == 2 ? String(parts[1]) : ""
            // `--reason --limit 5` is a missing reason. A value that does look like an option needs `=`.
            if parts.count == 1, let next = rest.first, !(next.hasPrefix("--") && Self.looksLikeOption(next)) { value = rest.removeFirst() }
            guard !value.isEmpty else { throw UsageError(message: "“\(option.name)” needs a value.") }
            if option == .table { tables.append(value) } else { values[option] = value }
        }
        return true
    }

    /// `-` is the standard input, and names of options have no spaces: `-- a comment` starts a statement.
    private static func looksLikeOption(_ argument: String) -> Bool {
        argument.hasPrefix("-") && argument != "-" && !argument.prefix { $0 != "=" }.contains(where: \.isWhitespace)
    }

    private func option(named name: String) throws(UsageError) -> Option {
        if let option = Option.allCases.first(where: { $0.name == name }), options.contains(option) { return option }
        let known = options.isEmpty ? "It has no options." : "Its options are \(options.map(\.name).joined(separator: ", "))."
        throw UsageError(message: "“\(AppIdentity.cliName) \(command.rawValue)” does not know the option “\(Self.shown(name))”. \(known)")
    }

    private var options: [Option] {
        switch command {
        case .guide, .mcp: []
        case .connections, .status: [.format]
        case .schema: [.reason, .database, .limit, .timeout, .format]
        case .query: [.reason, .database, .limit, .timeout, .format, .file, .noTransaction]
        case .dump: [.output, .table, .structureOnly, .dataOnly, .format, .force, .reason, .database, .timeout]
        case .restore: [.replaceExisting, .keepOwnership, .reason, .database, .timeout, .format]
        case .skill: [.dir, .force]
        }
    }

    // MARK: Meaning

    private mutating func invocation(_ arguments: ArraySlice<String>) throws(UsageError) -> Invocation {
        guard try split(arguments) else { return Invocation(action: .help(command)) }
        // The one of `dump` is for the file.
        let format = command == .dump ? nil : try choice(among: OutputFormat.allCases, \.rawValue)
        return Invocation(action: try action(), format: format)
    }

    /// The value of `--format`.
    private func choice<Format>(among all: [Format], _ name: (Format) -> String) throws(UsageError) -> Format? {
        guard let text = values[.format] else { return nil }
        guard let format = all.first(where: { name($0) == text }) else {
            throw UsageError(message: "“--format” must be one of \(all.map(name).joined(separator: ", ")), not “\(Self.shown(text))”.")
        }
        return format
    }

    private func action() throws(UsageError) -> Invocation.Action {
        switch command {
        case .connections, .status, .guide, .mcp:
            guard positionals.isEmpty else {
                throw UsageError(message: "“\(AppIdentity.cliName) \(command.rawValue)” takes no arguments, only options.")
            }
            switch command {
            case .guide: return .guide
            case .mcp: return .mcp
            case .status: return .status
            default: return .connections
            }
        case .skill: return try skill()
        case .schema:
            let options = try jobOptions()
            guard positionals.count <= 2 else { throw UsageError(message: "There are too many arguments. Describe one object at a time.") }
            return .schema(options, object: positionals.count == 2 ? positionals[1] : nil)
        case .query:
            let options = try jobOptions()
            guard positionals.count <= 2 else {
                throw UsageError(message: "There are too many arguments. The statement is a single one: put it in quotes.")
            }
            return .query(options, try source(positionals.count == 2 ? positionals[1] : nil))
        case .dump:
            let options = try jobOptions()
            guard positionals.count == 1 else {
                throw UsageError(message: "There are too many arguments. The file goes in “--output”, and each table in a “--table”.")
            }
            return .dump(options, try dumpOptions())
        case .restore:
            let options = try jobOptions()
            guard positionals.count <= 2 else { throw UsageError(message: "There are too many arguments. Restore one file at a time.") }
            guard positionals.count == 2, !positionals[1].isEmpty else { throw UsageError(message: "There is no file. Write its path after the connection.") }
            return .restore(options, path: positionals[1], RestoreOptions(replacesExisting: flags.contains(.replaceExisting), skipsOwnership: !flags.contains(.keepOwnership)))
        }
    }

    private func skill() throws(UsageError) -> Invocation.Action {
        let name = "\(AppIdentity.cliName) \(command.rawValue)"
        switch positionals {
        case []:
            guard values.isEmpty, flags.isEmpty else { throw UsageError(message: "“--dir” and “--force” are for “\(name) install”.") }
            return .skill
        case ["install"]: return .installSkill(SkillOptions(folder: values[.dir], replacesEdits: flags.contains(.force)))
        default: throw UsageError(message: "“\(name)” prints the skill, and “\(name) install” installs it. The folder goes in “--dir”.")
        }
    }

    private func dumpOptions() throws(UsageError) -> DumpOptions {
        guard let output = values[.output] else { throw UsageError(message: "There is no file for the dump. Use “--output <path>”.") }
        guard output != "-" else { throw UsageError(message: "A dump cannot go to the standard output. Use “--output <path>”.") }
        guard !flags.isSuperset(of: [.structureOnly, .dataOnly]) else { throw UsageError(message: "Use “--structure-only” or “--data-only”, not both.") }
        // The other engines have one format each, and then there is nothing to choose. The app knows which one is for which.
        return DumpOptions(output: output, replacesFile: flags.contains(.force), format: try choice(among: [.postgresCustom, .sqliteDatabase, .sql], \.commandName), tables: tables.isEmpty ? nil : tables,
                           content: flags.contains(.structureOnly) ? .structureOnly : flags.contains(.dataOnly) ? .dataOnly : .structureAndData)
    }

    private func source(_ argument: String?) throws(UsageError) -> StatementSource {
        switch (argument, values[.file]) {
        case (nil, nil):
            throw UsageError(message: "There is no statement. Write it after the connection, or use “--file <path>”, or “-” to read the standard input.")
        case (_?, _?): throw UsageError(message: "There are two statements. Use the argument or “--file”, not both.")
        case ("-", nil), (nil, "-"): return .standardInput
        case (let text?, nil): return .text(text)
        case (nil, let path?): return .file(path)
        }
    }

    private func jobOptions() throws(UsageError) -> JobOptions {
        guard let connection = positionals.first, !connection.isEmpty else {
            throw UsageError(message: "There is no connection. “\(AppIdentity.cliName) connections” lists them.")
        }
        guard !Self.mayHaveCredentials(connection) else {
            throw UsageError(message: """
                Use the alias of a connection, not a connection string or a name with “@”, “=”, “:” or “/”. \
                “\(AppIdentity.cliName) connections” lists them.
                """)
        }
        var options = JobOptions(connection: connection, database: values[.database], reason: values[.reason])
        options.usesTransaction = !flags.contains(.noTransaction)
        if let limit = try number(.limit, in: 1...Int(Int32.max)) { options.rowLimit = limit }
        let isTransfer = command == .dump || command == .restore
        let longest = Int((isTransfer ? AgentJob.maximumTransferTimeout : AgentJob.maximumTimeout) / .seconds(1))
        if let seconds = try number(.timeout, in: 1...longest, unit: "of seconds ") { options.timeout = .seconds(seconds) }
        return options
    }

    private func number(_ option: Option, in range: ClosedRange<Int>, unit: String = "") throws(UsageError) -> Int? {
        guard let text = values[option] else { return nil }
        guard let number = Int(text), range.contains(number) else {
            throw UsageError(message: "“\(option.name)” must be a whole number \(unit)from \(range.lowerBound) to \(range.upperBound), not “\(Self.shown(text))”.")
        }
        return number
    }

    // MARK: Messages

    private static var commandList: String { "The commands are \(CommandName.allCases.map(\.rawValue).joined(separator: ", "))." }

    private static func unknownCommand(_ text: String) -> UsageError {
        if text.hasPrefix("-") { return UsageError(message: "The command goes first, and then its options. \(commandList)") }
        let isWord = text.count <= 20 && text.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || $0 == "-" }
        return UsageError(message: (isWord ? "There is no command “\(text)”. " : "The first argument is not a command. ") + commandList)
    }

    /// Connection strings of any kind, also without a scheme: `user:password@host`, `host=db password = …`.
    static func mayHaveCredentials(_ text: String) -> Bool { text.contains { "@=:/".contains($0) } }

    private static func shown(_ text: String) -> String { UntrustedText.singleLine(text, limit: 40) }
}
