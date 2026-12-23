import Foundation

/// The command lines that the panels of the services give, and the ones that people copy from a terminal: `psql`, `mysql`, `mongosh`,
/// `mongodump`, `redis-cli`, … They are read for the server that they connect to. Nothing in them is run or kept.
struct ToolCommand {
    /// What an option of a tool means for the connection.
    enum Meaning {
        case host, port, user, database
        /// Without a value, it asks for the password.
        case password
        /// Its value is always in the same word.
        case attachedPassword
        case prompt
        /// A connection string, the settings of libpq, or the name of a database.
        case address
        case parameter(String)
        /// Has no value.
        case flag(String, String)
        /// Has no value, and says nothing about the server.
        case ignored
        /// The same, with a value.
        case skipped
    }

    struct Tool {
        /// `sqlite3` is read by `SQLiteAddress`.
        var engine: Engine
        var options: [String: Meaning]
        /// What the words that are not options say, in their order.
        var positions: [Meaning] = []
        /// A user without a password makes it ask.
        var asksForPassword = false
        /// An option that is not in the list takes the word after it.
        var skipsUnknown = false
    }

    private let command: ShellCommand
    private let tool: Tool
    private var settings: [(key: String, value: String)] = []
    private var hosts: String?
    private var address: String?
    private var password: String?
    private var asksForPassword = false

    static func read(_ text: PastedText) throws -> ParsedConnection? {
        guard let command = text.command, let tool = tools[command.tool], command.isEvident else { return nil }
        if tool.engine == .sqlite { return try SQLiteAddress.parse(command: command, tool) }
        return try ToolCommand(command, tool).connection(in: text)
    }

    private init(_ command: ShellCommand, _ tool: Tool) {
        (self.command, self.tool) = (command, tool)
        for (meaning, value) in Self.read(command.words, tool) { take(meaning, value) }
    }

    // MARK: Words

    /// The options and the other words that the tool knows, in their order.
    static func read(_ words: [String], _ tool: Tool) -> [(Meaning, String?)] {
        var words = words[...], positions = tool.positions[...]
        var result: [(Meaning, String?)] = []
        while let word = words.popFirst() {
            if word.hasPrefix("-"), word.count > 1 {
                if word != "--" { readOption(word, &words, tool, &result) }
            } else if let meaning = positions.popFirst() {
                result.append((meaning, word))
            }
        }
        return result
    }

    private static func readOption(_ word: String, _ words: inout ArraySlice<String>, _ tool: Tool, _ result: inout [(Meaning, String?)]) {
        guard word.hasPrefix("--") || tool.options[word] != nil else { return readLetters(word, &words, tool, &result) }
        let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        // The ones of MySQL take `_` as `-`.
        let name = String(parts[0]).replacing("_", with: tool.engine == .mysql ? "-" : "_")
        let value = parts.count == 2 ? String(parts[1]) : nil
        let isValueNext = words.first.map { !$0.hasPrefix("-") } ?? false
        guard let meaning = tool.options[name] else {
            if value == nil, tool.skipsUnknown, isValueNext, words.first?.contains("://") == false { words.removeFirst() }
            return
        }
        switch meaning {
        case .prompt, .flag, .ignored, .attachedPassword: result.append((meaning, value))
        case .password: result.append((meaning, value ?? (isValueNext ? words.popFirst() : nil)))
        case .host, .port, .user, .database, .address, .parameter, .skipped: result.append((meaning, value ?? words.popFirst()))
        }
    }

    /// `-psecret`, or several letters without a value: `-qAt`.
    private static func readLetters(_ word: String, _ words: inout ArraySlice<String>, _ tool: Tool, _ result: inout [(Meaning, String?)]) {
        var letters = word.dropFirst()
        while let letter = letters.popFirst() {
            guard let meaning = tool.options["-\(letter)"] else { continue }
            switch meaning {
            case .prompt, .flag, .ignored: result.append((meaning, nil))
            case .attachedPassword: return result.append((meaning, letters.isEmpty ? nil : String(letters)))
            case .password, .host, .port, .user, .database, .address, .parameter, .skipped:
                return result.append((meaning, letters.isEmpty ? words.popFirst() : String(letters)))
            }
        }
    }

    private mutating func take(_ meaning: Meaning, _ value: String?) {
        switch meaning {
        case .host: hosts = value
        case .port: settings.append(("port", value ?? ""))
        case .user: settings.append(("user", value ?? ""))
        case .database: settings.append(("database", value ?? ""))
        case .password, .attachedPassword: if let value, !value.isEmpty { password = value } else { asksForPassword = true }
        case .prompt: asksForPassword = true
        case .address: address = value
        case .parameter(let name): settings.append((name, value ?? ""))
        case .flag(let name, let value): settings.append((name, value))
        case .ignored, .skipped: break
        }
    }

    // MARK: Connection

    private static let notice = "Only the server and the login were taken from the command. Nothing in it is run."

    private func connection(in text: PastedText) throws -> ParsedConnection {
        if let match = ConnectionStringLocator.locateURIs(in: [command.line]).first {
            // The options of a tool mean nothing for the server of another one.
            guard match.scheme.service == nil, match.scheme.engine == tool.engine else { return try ConnectionStringParser.parse(String(match.whole)) }
            return try ConnectionStringParser.parseServer(match) { try complete(&$0, in: text) }
        }
        var draft = ConnectionDraft(engine: tool.engine)
        if let address {
            if tool.engine == .postgres, let pairs = try LibpqConninfo.parse(address.scalars, isWhole: true) {
                draft.parameters = ConnectionParameters(pairs)
            } else {
                readAddress(address.scalars, &draft)
            }
        }
        try complete(&draft, in: text)
        // Every tool goes to this Mac when it has no host.
        if draft.hosts.isEmpty, !draft.parameters.contains("host", "hostaddr", "socket", "service") { draft.hosts = [HostToken(host: "localhost")] }
        return try draft.finish()
    }

    /// `psql shop`, `mongosh shop`, `mongosh db.acme.io:27017/shop`
    private func readAddress(_ text: Scalars, _ draft: inout ConnectionDraft) {
        guard tool.engine == .mongodb, text.contains(where: { ":/.".unicodeScalars.contains($0) }) else { return draft.readDatabase(path: text) }
        let slash = text.firstIndex(of: "/") ?? text.endIndex
        // It can also be the script that `mongosh` runs.
        guard !String(text).hasSuffix(".js"), let hosts = try? HostList.parse(text[..<slash]) else { return }
        draft.hosts = hosts
        draft.readDatabase(path: text[slash...].dropFirst())
    }

    /// The variable with the password. The other tools take none from there.
    private var passwordVariable: String? {
        switch tool.engine {
        case .postgres: "PGPASSWORD"
        case .mysql: "MYSQL_PWD"
        case .redis: "REDISCLI_AUTH"
        case .mongodb, .memcached, .sqlite, .bigquery: nil
        }
    }

    /// The one of the lines before the command can be for another server: `export PGHOST=… PGPASSWORD=…`.
    private func inheritedPassword(_ name: String, for draft: ConnectionDraft, in variables: PastedVariables) -> String? {
        guard tool.engine == .postgres, let server = variables["PGHOST"] else { return variables[name] }
        var parameters = draft.parameters
        let host = parameters.take("host") ?? draft.hosts.first?.host
        return host == server && variables.isSet(name, for: "PGHOST") ? variables[name] : nil
    }

    /// Adds what the command says next to its connection string, which wins. Variables are last.
    private func complete(_ draft: inout ConnectionDraft, in text: PastedText) throws {
        draft.notes.append(Self.notice)
        let own = PastedVariables(command.variables)

        var settings = settings, host = hosts
        if tool.engine == .postgres {
            func variable(_ name: String) -> String? { own[name] ?? text.inherited[name] }
            settings += ServerVariables.libpq.compactMap { name, key in variable(name).map { (key, $0) } }
            host = host ?? variable("PGHOST")
        }
        if let host { try readHosts(host, &draft) }
        try draft.complete(settings)

        guard draft.password?.isEmpty != false, !draft.missing.contains(.password), !draft.parameters.contains("password") else { return }
        if let secret = password ?? passwordVariable.flatMap({ own[$0] ?? inheritedPassword($0, for: draft, in: text.inherited) }) { return draft.setPassword(secret) }
        if let passwordVariable, own.values[passwordVariable] == nil, text.text.contains(passwordVariable + "=") {
            draft.missing.insert(.password)
            draft.notes.append("The text has a password, but not for this command, so it was not used. Type the one of this server.")
            return
        }
        let hasUser = draft.username?.isEmpty == false || draft.parameters.contains("user")
        guard asksForPassword || (tool.asksForPassword && hasUser), !draft.logsInWithCertificate else { return }
        draft.missing.insert(.password)
        draft.notes.append("The command asks for the password. Type it.")
    }

    private func readHosts(_ text: String, _ draft: inout ConnectionDraft) throws {
        guard draft.hosts.allSatisfy({ $0.host.isEmpty && !$0.isPlaceholder }), !draft.parameters.contains("host", "hostaddr") else { return }
        var list = text.scalars
        // `rs0/a.acme.io:27017,b.acme.io`
        if tool.engine == .mongodb, let slash = list.firstIndex(of: "/"), slash > list.startIndex {
            draft.parameters.complete("replicaSet", String(list[..<slash]))
            list = list[(slash + 1)...]
        }
        guard CloudSQLInstance(text) == nil else { return draft.hosts = [HostToken(host: text)] }
        do { draft.hosts = try HostList.parse(list) } catch { throw error.error }
    }
}

extension ConnectionDraft {
    /// Adds the settings that the text does not have yet. The first one of each name wins.
    mutating func complete(_ settings: [(key: String, value: String)]) throws {
        for (key, value) in settings where !value.isEmpty {
            switch key {
            case "port":
                guard port == nil else { continue }
                do { port = try HostList.port(value.scalars) } catch { throw error.error }
            case "user": if username?.isEmpty != false, !missing.contains(.username), !parameters.contains("user", "username") { setUsername(value) }
            case "database":
                guard database?.isEmpty != false, !missing.contains(.database), !parameters.contains("dbname") else { continue }
                if Placeholder.isValue(value) { readDatabase(path: value.scalars) } else { database = value }
            default: parameters.complete(key, value)
            }
        }
    }
}
