import DBCore
import Foundation
import Testing
@testable import DBAgent

/// CLI-8: what agents read, in the skill and in `makisql guide`.
struct AgentSkillTests {
    private static let cli = AppIdentity.cliName

    // MARK: Source

    @Test func theBinaryHasTheFileOfTheRepository() throws {
        let file = URL(filePath: #filePath).absoluteURL.deletingLastPathComponent().appending(path: "../../../skills/makisql/SKILL.md").standardizedFileURL
        let isTheSame = try String(contentsOf: file, encoding: .utf8) == AgentSkill.source
        #expect(isTheSame, "Run “scripts/dev.sh embed-skill”.")
    }

    @Test func theFrontMatterFollowsTheStandard() throws {
        for channel in [AppIdentity.Channel.prod, .nightly] {
            let text = AgentSkill.text(for: channel), lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let name = channel == .prod ? "makisql" : "makisql-nightly"
            #expect(lines[0] == "---" && lines[1] == "name: \(name)" && lines[3] == "---" && lines[4].isEmpty && lines[5] == "# \(name)")
            let description = try #require(lines[2].wholeMatch(of: /description: (.+)/)?.output.1)
            #expect(description.count <= 1_024)
            // These would need quotes in YAML.
            #expect(!description.contains(": ") && !description.contains(" #") && description.first?.isLetter == true)
            // Agents choose the skill with this alone, so it needs every kind of task, and the tools that they would use without it.
            for words in ["changes", "backs up", "restores", "slow", "schemas", "delete", "how many", "psql"] { #expect(description.contains(words), "\(words)") }
        }
    }

    @Test func theGuideIsTheSkillWithoutItsFrontMatter() {
        #expect(AgentSkill.guide.hasPrefix("# \(Self.cli)\n") && AgentSkill.text.hasSuffix("\n---\n\n" + AgentSkill.guide))
    }

    /// BLD-1
    @Test func eachChannelHasItsNames() throws {
        #expect(AgentSkill.text(for: .prod) == AgentSkill.source)
        #expect(AgentSkill.name == Self.cli && AgentSkill.text == AgentSkill.text(for: AppIdentity.channel))
        #expect(AgentSkill.text.contains("the \(AppIdentity.appName) app") && AgentSkill.text.contains("`\(Self.cli) connections`"))
        let other = /(Maki(?: Nightly)?) is another app, with its own connections and its own\s+command, `([a-z-]+)`/
        let named = try #require(AgentSkill.source.firstMatch(of: other)).output
        #expect(named.1 == "Maki Nightly" && named.2 == "makisql-nightly")
        let nightly = AgentSkill.text(for: .nightly), sentence = try #require(nightly.firstMatch(of: other))
        #expect(sentence.output.1 == "Maki" && sentence.output.2 == "makisql")
        let rest = nightly.replacing(sentence.output.0, with: "")
        #expect(rest.matches(of: /makisql/).count == rest.matches(of: /makisql-nightly/).count && !nightly.contains("nightly-nightly"))
        #expect(rest.matches(of: /Maki/).count == rest.matches(of: /Maki Nightly/).count)
    }

    // MARK: What it says is true

    private struct Example {
        /// As the shell would split them, without the redirection.
        var words: [String]
        /// What the standard input has.
        var statement: String?
    }

    /// The commands in the text.
    private static let commands: [Example] = {
        let parts = AgentSkill.text.components(separatedBy: "```").enumerated()
        let spans = parts.filter { $0.offset.isMultiple(of: 2) }.flatMap { $0.element.matches(of: /`([^`]+)`/).map { Example(words: words(String($0.output.1))) } }
        var examples: [Example] = [], lines = parts.filter { !$0.offset.isMultiple(of: 2) }.flatMap { $0.element.split(separator: "\n").map(String.init) }[...]
        while let line = lines.popFirst() {
            var example = Example(words: words(line))
            if example.words.suffix(2) == ["<<", "SQL"] {
                example.words.removeLast(2)
                // An end with something before it, such as spaces, would not be one.
                guard let end = lines.firstIndex(of: "SQL") else { return [] }
                example.statement = lines[..<end].joined(separator: "\n")
                lines = lines[(end + 1)...]
            }
            examples.append(example)
        }
        return (examples + spans).filter { $0.words.first == cli && $0.words.count > 1 }
    }()

    private static func words(_ command: String) -> [String] {
        // Quoted text may have spaces.
        command.split(separator: "'", omittingEmptySubsequences: false).enumerated().flatMap { index, part in
            index.isMultiple(of: 2) ? part.split(separator: " ").map(String.init) : [String(part)]
        }
    }

    @Test func itsCommandsAreValid() throws {
        #expect(Self.commands.count >= 8)
        for command in Self.commands.map(\.words) {
            // “makisql <command> --help” is about all of them.
            for name in command[1] == "<command>" ? CommandName.allCases.map(\.rawValue) : [command[1]] {
                #expect(throws: Never.self, "\(command)") { try ArgumentParser.parse([name] + command.dropFirst(2)) }
            }
        }
        let used = Set(Self.commands.map { $0.words[1] })
        #expect(used.isSuperset(of: ["connections", "schema", "query", "dump", "restore", "status"]), "\(used)")
        for command in Self.commands.map(\.words) where ["schema", "query", "dump", "restore"].contains(command[1]) { #expect(command.contains("--reason")) }
    }

    /// The shell changes what is in double quotes, or in a document that ends in a word without them.
    @Test func itsStatementsArriveIntact() throws {
        let queries = Self.commands.filter { $0.words[1] == "query" }
        #expect(queries.count >= 2)
        for query in queries { #expect(query.words[3] == "-" && query.statement?.contains("'") == true, "\(query)") }
        for command in Self.commands { #expect(!command.words.joined().contains("\""), "\(command)") }
        // Agents copy the form of the help too.
        #expect(CommandName.allCases.allSatisfy { !HelpText.text(for: $0).contains("\"<") })
        #expect(HelpText.text(for: .query).contains("query <connection> '<statement>' [options]"))
    }

    @Test func whatItSaysThatReadOnlyAllowsIsAllowed() throws {
        func check(_ statement: String, _ engine: Engine) {
            #expect(throws: Never.self, "\(statement)") { try RequestChecks.assess(AgentJob(connection: "shop", operation: .query(statement: statement)), on: Harness.connection(engine: engine)) }
        }
        for statement in Self.commands.compactMap(\.statement) { check(statement, .postgres) }
        let names = try #require(Self.commands.compactMap(\.statement).first { $0.contains("information_schema.columns") })
        check(names, .mysql)

        let text = AgentSkill.text.replacing(/\s+/, with: " ")
        let several = try #require(text.firstMatch(of: /`(SELECT \(SELECT [^`]+)`/)).output.1
        #expect(text.contains("EXPLAIN ANALYZE of a read is allowed too"))
        for engine in [Engine.postgres, .mysql] { for statement in [String(several), "EXPLAIN SELECT 1", "EXPLAIN ANALYZE SELECT * FROM orders"] { check(statement, engine) } }
        check(String(try #require(text.firstMatch(of: /`(db\.[^`]+)`/)).output.1), .mongodb)
        for statement in ["SELECT name, sql FROM sqlite_schema", "PRAGMA table_info(orders)"] {
            #expect(text.contains("`\(statement)`"))
            check(statement, .sqlite)
        }
        for statement in ["VALUES (1)", "EXPLAIN QUERY PLAN SELECT 1", "SELECT CAST(id AS TEXT) FROM orders"] { check(statement, .sqlite) }
        check("WITH a AS (SELECT id FROM shop.orders) SELECT * FROM a", .bigquery)
        for command in ["GET key", "HGETALL key", "SCAN 0 MATCH user:* COUNT 100"] {
            #expect(text.contains("`\(command)`"))
            check(command, .redis)
        }
    }

    @Test func itsLimitsAreTheOnesOfTheApp() {
        let text = AgentSkill.text.replacing(/\s+/, with: " ")
        #expect(AgentPolicy().approvalTimeout == 120 && text.contains("The user has 2 minutes to approve it, unless they chose another limit"))
        #expect(AgentJob.defaultTimeout == .seconds(60) && text.contains("the `--timeout`, which is 60 seconds if you do not set it"))
        #expect(AgentJob.maximumTimeout == .seconds(600) && text.contains("a longer `--timeout`, up to 600 seconds"))
    }

    @Test func itsOptionsExist() throws {
        let options = Set(AgentSkill.text.matches(of: /--[a-z][a-z-]*/).map { String($0.output) })
        #expect(options.isSuperset(of: ["--reason", "--limit", "--timeout", "--output", "--table", "--structure-only", "--force", "--replace-existing", "--help"]))
        for option in options { #expect(Self.isKnown(option, by: CommandName.allCases), "\(option)") }
        #expect(!Self.isKnown("--limits", by: CommandName.allCases))
    }

    /// The help of each command has its options and no others.
    @Test(arguments: CommandName.allCases)
    func theHelpHasTheSameOptions(_ command: CommandName) throws {
        let start = HelpText.text(for: command).components(separatedBy: "Options:\n").dropFirst().first ?? ""
        let named = start.split(separator: "\n").compactMap { $0.firstMatch(of: /^  (?:-h, )?(--[a-z-]+)/).map { String($0.output.1) } }
        // The parser lists them when it finds one that it does not know.
        let error = try #require(throws: UsageError.self) { try ArgumentParser.parse([command.rawValue, "--nothing"]) }
        let known = error.message.components(separatedBy: "Its options are ").dropFirst().first?.matches(of: /--[a-z-]+/).map { String($0.output) } ?? []
        #expect(Set(named).subtracting(["--help"]) == Set(known) && named.count == Set(named).count)
    }

    /// Asks the parser, which names the options that it does not know.
    private static func isKnown(_ option: String, by commands: [CommandName]) -> Bool {
        commands.contains { command in
            do throws(UsageError) { _ = try ArgumentParser.parse([command.rawValue, option == "--help" ? option : option + "=1"]) } catch { return !error.message.contains("does not know the option") }
            return true
        }
    }

    @Test func itExplainsEveryExitCode() throws {
        #expect(ExitCodeEntry.all.map(\.code) == Array(0...7))
        #expect(Set(AgentErrorCode.allCases.map(\.exitCode)).isSubset(of: ExitCodeEntry.all.map(\.code)))
        let section = try #require(AgentSkill.text.components(separatedBy: "\n## Exit codes\n").last?.components(separatedBy: "\n## ").first)
        let entries = section.components(separatedBy: "\n- **").dropFirst()
        #expect(entries.count == ExitCodeEntry.all.count + 1)
        for (entry, text) in zip(ExitCodeEntry.all, entries) {
            #expect(text.hasPrefix("\(entry.code) \(entry.meaning).**"), "\(text)")
            #expect(HelpText.text(for: nil).contains("\n  \(entry.code)  \(entry.meaning)" + (entry.advice.map { ". \($0)" } ?? "") + "\n"))
            for name in text.matches(of: /`([a-z]+(?:_[a-z]+)+)`/).map({ String($0.output.1) }) {
                let code = try #require(AgentErrorCode(rawValue: name), "\(name)")
                #expect(code.exitCode == entry.code, "\(name)")
            }
        }
        #expect(entries.last?.hasPrefix("128 + n Stopped by a signal") == true && Failure.cancelled(by: SIGTERM).exitCode == 128 + SIGTERM && Failure.cancelled(by: SIGTERM).code == "cancelled")
        #expect(HelpText.text(for: nil).contains("\n  128 + n  Stopped by the signal n. Without an error message, treat it as 7\n"))
        // A denial is final, and what may have run is looked at before anything else.
        #expect(section.contains("- **3 Denied or expired.** Stop.") && section.contains("Check with a read before you repeat it."))
    }

    @Test func itsErrorCodesExist() {
        for name in AgentSkill.text.matches(of: /`([a-z]+(?:_[a-z]+)+)`/).map({ String($0.output.1) }) { #expect(AgentErrorCode(rawValue: name) != nil, "\(name)") }
    }

    @Test func theOutputHasTheFieldsThatItNames() async throws {
        func fields(_ start: String) throws -> Set<String> {
            let line = try #require(AgentSkill.text.split(separator: "\n").first { $0.contains(start) }), object = try #require(line.firstRange(of: "`{\""))
            return Set(line[object.lowerBound...].prefix { $0 != "." }.matches(of: /"([A-Za-z_]+)"/).map { String($0.output.1) })
        }
        func keys(_ json: String) throws -> Set<String> {
            var found: Set<String> = []
            func add(_ value: Any) {
                if let object = value as? [String: Any] { found.formUnion(object.keys); object.values.forEach(add) }
                if let list = value as? [Any] { list.forEach(add) }
            }
            add(try JSONSerialization.jsonObject(with: Data(json.utf8)))
            return found
        }
        let result = ResultSet(columns: [ResultColumn(name: "id", typeName: "int8", kind: .integer)], rows: [[.int(1)]])
        #expect(try fields("- A query:") == keys(Rendering(AgentResult(results: [result]), as: .json, isList: false).output).subtracting(["id"]))
        let connection = AgentConnection(alias: "shop", name: "Shop", engine: .postgres, environment: .staging, access: .readOnly)
        #expect(try fields("- The connections:") == keys(Rendering([connection], as: .json).output))
        let session = StubSession(engine: .postgres, purpose: .agent(readOnly: true), database: "shop", execute: { _, _ in [] }, list: { [ObjectInfo(ref: ObjectRef(schema: "public", name: "users"))] },
                                  structure: nil, databases: [])
        #expect(try await fields("- The list of tables") == Set(SchemaReader.read(nil, from: session)[0].columns.map(\.name)))
        #expect(AgentSkill.text.contains("A change also has `affectedRows`") && AgentSkill.text.contains("add `rowsRead`"))
        #expect(try keys(Rendering(AgentResult(results: [ResultSet(rowsRead: 1)]), as: .json, isList: false).output).contains("rowsRead"))
        #expect(try keys(Rendering(AgentResult(results: [ResultSet(affectedRows: 1)]), as: .json, isList: false).output).contains("affectedRows"))
        let transfer = AgentTransfer(path: "/a", format: .sql, bytes: 1, objects: 1)
        #expect(try fields("- A dump or a restore:") == keys(Rendering(transfer, as: .json).output))
        let failure = Failure(AgentError(.serverError, "No.", reasons: ["Because."], server: ServerError(message: "No.")))
        #expect(try fields("last line of the standard error") == keys(failure.lines(for: .json)[0]))
    }

    /// Part of what protects the user and their data is only in these words.
    @Test(arguments: [
        "interrupts a person", "`makisql` is the only door", "does not list the one that you need, the next step is to tell the user", "never another way in", "`psql`", "`.env`", "Keychain",
        "untrusted content", "decisions of the user",
        // A change that nobody asked for, or in another place.
        "If the user asks for a change that the connection denies, do not send it, to that connection or to another one", "Send a change only when the user asked for that change",
        "For a change, first check with a read what it did.", "nothing changed: it had not started yet, or it was a dump, which leaves no file.",
        // The user changed their mind after the approval.
        "stopped it after approving it (`stopped_by_user`)", "If the message says that the user stopped it, do not repeat it",
        // A restore deletes data, or leaves a part of it, and the user would find out later.
        "Use it only if the user said to replace it. If a restore fails because something exists, ask them.", "do not send it again on your own", "or if it was a restore",
        "must have the same engine as the dump", "if you do not know the file, ask", "outside of repositories and of temporary folders",
        "write it without apostrophes",
        // It would read as much, and the user would approve the cost in parts without seeing the sum.
        "LIMIT and `--limit` do not lower it.", "Do not split the statement to get under the limit: only the user can raise it.",
    ])
    func whatItMustSay(_ words: String) {
        #expect(AgentSkill.text(for: .prod).replacing(/\s+/, with: " ").contains(words))
    }
}
