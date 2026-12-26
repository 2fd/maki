import DBCore
import Testing
@testable import DBAgent

/// CLI-1, CLI-2
struct ArgumentParserTests {
    private func parse(_ arguments: String...) throws -> Invocation { try ArgumentParser.parse(arguments) }

    private func mistake(_ arguments: String...) -> UsageError? {
        do { _ = try ArgumentParser.parse(arguments) } catch { return error }
        return nil
    }

    @Test func everyOptionReachesTheRequest() throws {
        let invocation = try parse("query", "shop", "SELECT 1", "--reason", "To count", "--database=other", "--limit", "20", "--timeout=5", "--format", "csv")
        #expect(invocation.format == .csv)
        guard case .query(let options, .text("SELECT 1")) = invocation.action else { return #expect(Bool(false), "\(invocation)") }
        #expect(options.job(.query(statement: "SELECT 1")) == AgentJob(connection: "shop", operation: .query(statement: "SELECT 1"), database: "other",
                                                                       reason: "To count", rowLimit: 20, timeout: .seconds(5)))
    }

    @Test func optionsMayGoAnywhereAfterTheCommand() throws {
        let expected = try parse("query", "shop", "SELECT 1", "--limit", "5", "--reason", "why")
        #expect(try parse("query", "--limit", "5", "shop", "--reason=why", "SELECT 1") == expected)
    }

    @Test func whatIsLeftOutHasTheDefaults() throws {
        #expect(try parse("query", "shop", "SELECT 1") == Invocation(action: .query(JobOptions(connection: "shop"), .text("SELECT 1"))))
        #expect(JobOptions(connection: "shop").rowLimit == 1_000)
        #expect(try parse("schema", "shop") == Invocation(action: .schema(JobOptions(connection: "shop"), object: nil)))
        #expect(try parse("schema", "shop", "public.users") == Invocation(action: .schema(JobOptions(connection: "shop"), object: "public.users")))
    }

    @Test func theStatementCanComeFromAFileOrTheStandardInput() throws {
        let options = JobOptions(connection: "shop")
        #expect(try parse("query", "shop", "--file", "q.sql").action == .query(options, .file("q.sql")))
        #expect(try parse("query", "shop", "-").action == .query(options, .standardInput))
        #expect(try parse("query", "shop", "--file", "-").action == .query(options, .standardInput))
    }

    @Test func aStatementMayStartWithDashes() throws {
        let options = JobOptions(connection: "shop")
        #expect(try parse("query", "shop", "-- all of them\nSELECT 1").action == .query(options, .text("-- all of them\nSELECT 1")))
        #expect(try parse("query", "shop", "--all of them = 3\nSELECT 1").action == .query(options, .text("--all of them = 3\nSELECT 1")))
        #expect(try parse("query", "--", "shop", "--limit").action == .query(options, .text("--limit")))
    }

    @Test func aValueThatLooksLikeAnOptionNeedsAnEqualsSign() throws {
        #expect(mistake("query", "shop", "SELECT 1", "--reason", "--limit", "5")?.message == "“--reason” needs a value.")
        guard case .query(let options, _) = try parse("query", "shop", "SELECT 1", "--reason=--limit=5").action else { return #expect(Bool(false)) }
        #expect(options.reason == "--limit=5")
    }

    /// CLI-7
    @Test func dumps() throws {
        #expect(try parse("dump", "shop", "--output", "a.dump").action == .dump(JobOptions(connection: "shop"), DumpOptions(output: "a.dump")))
        let all = try parse("dump", "--force", "shop", "--table", "users", "--structure-only", "--table=public.orders", "--format", "sql", "--output=-a", "--timeout", "7200", "--reason", "why", "--database", "d")
        #expect(all.format == nil)
        #expect(all.action == .dump(JobOptions(connection: "shop", database: "d", reason: "why", timeout: .seconds(7_200)),
                                    DumpOptions(output: "-a", replacesFile: true, format: .sql, tables: ["users", "public.orders"], content: .structureOnly)))
        guard case .dump(_, let data) = try parse("dump", "shop", "--output", "a", "--data-only", "--format=custom").action else { return #expect(Bool(false)) }
        #expect(data.content == .dataOnly && data.format == .postgresCustom)
    }

    @Test func restores() throws {
        #expect(try parse("restore", "shop", "a.dump") == Invocation(action: .restore(JobOptions(connection: "shop"), path: "a.dump", RestoreOptions())))
        #expect(try parse("restore", "--replace-existing", "shop", "--keep-ownership", "a.dump", "--timeout", "604800", "--format", "table")
            == Invocation(action: .restore(JobOptions(connection: "shop", timeout: .seconds(604_800)), path: "a.dump", RestoreOptions(replacesExisting: true, skipsOwnership: false)), format: .table))
    }

    @Test func helpAndVersion() throws {
        #expect(try parse("--help").action == .help(nil))
        #expect(try parse("-h").action == .help(nil))
        #expect(try parse("help").action == .help(nil))
        #expect(try parse("--version").action == .version)
        for command in CommandName.allCases {
            #expect(try parse(command.rawValue, "--help").action == .help(command))
            #expect(try parse("help", command.rawValue).action == .help(command))
        }
        #expect(try parse("query", "shop", "--limit", "5", "-h").action == .help(.query))
    }

    @Test(arguments: [
        (["query"], "There is no connection."),
        (["query", ""], "There is no connection."),
        (["schema"], "There is no connection."),
        (["query", "shop"], "There is no statement."),
        (["query", "shop", "SELECT", "1"], "There are too many arguments. The statement is a single one"),
        (["schema", "shop", "a", "b"], "There are too many arguments."),
        (["query", "shop", "SELECT 1", "--file", "q.sql"], "There are two statements."),
        (["query", "shop", "-", "--file", "-"], "There are two statements."),
        (["query", "shop", "SELECT 1", "--limit"], "“--limit” needs a value."),
        (["query", "shop", "SELECT 1", "--reason="], "“--reason” needs a value."),
        (["query", "shop", "SELECT 1", "--database", ""], "“--database” needs a value."),
        (["query", "shop", "SELECT 1", "--limit", "5", "--limit=6"], "“--limit” is there twice."),
        (["query", "shop", "SELECT 1", "--limt", "5"], "“makisql query” does not know the option “--limt”. Its options are --reason, --database"),
        (["schema", "shop", "--file", "q.sql"], "“makisql schema” does not know the option “--file”."),
        (["connections", "--reason", "x"], "“makisql connections” does not know the option “--reason”. Its options are --format."),
        (["guide", "--format", "json"], "“makisql guide” does not know the option “--format”. It has no options."),
        (["status", "shop"], "“makisql status” takes no arguments"),
        (["dump"], "There is no connection."),
        (["dump", "shop"], "There is no file for the dump. Use “--output <path>”."),
        (["dump", "shop", "--output", "-"], "A dump cannot go to the standard output."),
        (["dump", "shop", "a.dump"], "There are too many arguments. The file goes in “--output”"),
        (["dump", "shop", "--output", "a", "--output", "b"], "“--output” is there twice."),
        (["dump", "shop", "--output", "a", "--force", "--force"], "“--force” is there twice."),
        (["dump", "shop", "--output", "a", "--force=yes"], "“--force” takes no value."),
        (["dump", "shop", "--output", "a", "--structure-only", "--data-only"], "Use “--structure-only” or “--data-only”, not both."),
        (["dump", "shop", "--output", "a", "--format", "json"], "“--format” must be one of custom, db, sql, not “json”."),
        (["dump", "shop", "--output", "a", "--limit", "5"], "“makisql dump” does not know the option “--limit”. Its options are --output, --table"),
        (["dump", "shop", "--output", "a", "--timeout", "604801"], "“--timeout” must be a whole number of seconds from 1 to 604800"),
        (["restore", "shop"], "There is no file. Write its path after the connection."),
        (["restore", "shop", "a", "b"], "There are too many arguments. Restore one file at a time."),
        (["restore", "shop", "a", "--force"], "“makisql restore” does not know the option “--force”."),
        (["query", "shop", "SELECT 1", "--format", "xml"], "“--format” must be one of table, json, jsonl, csv, not “xml”."),
    ])
    func mistakesAreNamed(_ arguments: [String], _ start: String) throws {
        let error = try #require(throws: UsageError.self) { try ArgumentParser.parse(arguments) }
        #expect(error.message.hasPrefix(start.replacing("makisql", with: AppIdentity.cliName)), "\(error.message)")
        #expect(error.command?.rawValue == arguments[0])
    }

    @Test(arguments: ["0", "-1", "1.5", "ten", "99999999999999999999", "2147483648", " 5"])
    func badLimits(_ text: String) {
        #expect(mistake("query", "shop", "SELECT 1", "--limit", text)?.message.hasPrefix("“--limit” must be a whole number from 1 to 2147483647, not “") == true)
    }

    @Test(arguments: ["0", "601", "30s", "nan", "-5"])
    func badTimeouts(_ text: String) {
        #expect(mistake("query", "shop", "SELECT 1", "--timeout", text)?.message == "“--timeout” must be a whole number of seconds from 1 to 600, not “\(text)”.")
    }

    @Test func theCommandGoesFirst() {
        #expect(mistake()?.message.hasPrefix("There is no command. The commands are connections, query,") == true)
        #expect(mistake("--limit", "5", "query")?.message.hasPrefix("The command goes first") == true)
        #expect(mistake("qeury", "shop")?.message.hasPrefix("There is no command “qeury”.") == true)
        #expect(mistake("help", "qeury")?.message.hasPrefix("There is no command “qeury”.") == true)
    }

    @Test func aMistakeKeepsTheFormatThatWasRead() {
        #expect(mistake("query", "shop", "--format", "table")?.format == .table)
        #expect(mistake("query", "shop", "--format", "xml")?.format == nil)
    }

    /// CON-9
    @Test(arguments: [
        ["query", "postgres://root:hunter2@db/shop", "SELECT 1"], ["schema", "host=db PASSWORD=hunter2"], ["postgres://root:hunter2@db/shop"],
        ["help", "postgres://root:hunter2@db/shop"], ["connections", "postgres://root:hunter2@db/shop"],
        ["query", "shop", "SELECT 1", "postgres://root:hunter2@db/shop"], ["schema", "shop", "users", "postgres://root:hunter2@db/shop"],
        ["query", "root:hunter2@db.example.com/shop", "SELECT 1"], ["schema", "host=db user=root password = hunter2"], ["schema", "hunter2@db"], ["schema", "root:hunter2"],
        ["query", "Server=db;Pwd=hunter2", "SELECT 1"],
    ])
    func connectionStringsAreRefusedAndNotRepeated(_ arguments: [String]) throws {
        let error = try #require(throws: UsageError.self) { try ArgumentParser.parse(arguments) }
        #expect(!error.message.contains("hunter2"))
    }
}
