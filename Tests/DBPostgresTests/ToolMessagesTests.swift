@testable import DBPostgres
import DBCore
import Foundation
import Testing

/// What a tool says in its standard error, and what goes through its connection.
@Suite struct ToolMessagesTests {
    private func log(_ text: String, inPiecesOf size: Int = .max) -> ToolLog {
        var log = ToolLog(), rest = Data(text.utf8)[...]
        while !rest.isEmpty {
            log.add(Data(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        log.finish()
        return log
    }

    // MARK: Log

    @Test(arguments: [1, 7, 4096]) func followsADump(size: Int) {
        let log = log("""
            pg_dump: last built-in OID is 16383
            pg_dump: reading extensions
            pg_dump: warning: could not find where to insert IF EXISTS in statement "x"
            pg_dump: creating TABLE "public.users"
            pg_dump: creating VIEW "public.active"
            pg_dump: creating SEQUENCE "public.users_id_seq"
            pg_dump: processing data for table "public.users"
            pg_dump: dumping contents of table "public.users"
            pg_dump: dumping contents of table "public.it's "odd""

            """, inPiecesOf: size)
        #expect(log.current == "public.it's \"odd\"")
        #expect(log.tables == 2)
        #expect(log.relations == 2)
        #expect(log.warnings == ["could not find where to insert IF EXISTS in statement \"x\""])
        #expect(log.failure == nil)
    }

    @Test func followsARestore() {
        let log = log("""
            pg_restore: connecting to database for restore
            pg_restore: creating TABLE "public.users"
            pg_restore: creating MATERIALIZED VIEW "public.totals"
            pg_restore: processing data for table "public.users"
            pg_restore: creating INDEX "public.users_name"
            """)
        #expect(log.current == "Creating index public.users_name")
        #expect(log.tables == 1)
        #expect(log.relations == 2)
    }

    /// The statement that failed can have a password, and the lines of the server quote it too.
    @Test func neverRepeatsTheStatementThatFailed() {
        let log = log("""
            pg_restore: while PROCESSING TOC:
            pg_restore: from TOC entry 215; 1259 16385 SERVER other ana
            pg_restore: error: could not execute query: ERROR:  option "user" not found
            LINE 1: CREATE SERVER other OPTIONS (password 'hunter2');
                                                 ^
            HINT:  Try another one.
            Command was: CREATE SERVER other OPTIONS (password 'hunter2');
            CREATE USER MAPPING OPTIONS (password 'hunter2');


            pg_restore: detail: Query was: SELECT 'hunter2'
            """)
        #expect(log.failure == "could not execute query: ERROR: option \"user\" not found")
        #expect(log.failedEntry == "SERVER other ana")
    }

    @Test func keepsAFewWarnings() {
        let log = log((0..<80).map { "pg_dump: warning: number \($0)\n" }.joined())
        #expect(log.warnings.count == 51)
        #expect(log.warnings.last == "There are 30 more warnings like these.")
    }

    @Test func aWarningDoesNotGrowForever() {
        let log = log("pg_dump: warning: odd\n" + String(repeating: "pg_dump: detail: \(String(repeating: "x", count: 400))\n", count: 500))
        #expect(log.warnings.count == 1)
        #expect(log.warnings[0].count < 2000)
    }

    @Test func ignoresNoticesAndCleansWhatItShows() {
        let log = log("NOTICE:  nothing\npg_dump: [archiver] \u{202E}reading\u{7} \u{1B}[31mdata\nWARNING:  no privileges were granted\nrest of it\n")
        #expect(log.current == "Reading [31mdata")
        #expect(log.warnings == ["no privileges were granted"])
    }

    @Test func aLineWithoutEndDoesNotFillTheMemory() {
        var log = ToolLog()
        log.add(Data("pg_dump: error: ".utf8))
        for _ in 0..<200 { log.add(Data(repeating: 0x78, count: 1 << 20)) }
        log.finish()
        #expect(log.failure?.count == 500)
    }

    // MARK: Answers of the server

    @Test(arguments: [1, 3, 5, 8, 1 << 16]) func readsWhatMattersInAnyPieces(size: Int) throws {
        let error = Bytes.message("E", FakeBackend.report(["S": "ERROR", "C": "42P01", "M": "gone"]))
        let row = Bytes.message("D", Bytes().raw(Data(repeating: 0x5A, count: 300)))
        let stream = Bytes.message("T", Bytes().raw(Data("CZE".utf8))) + row + row + Bytes.message("C", Bytes().string("SELECT 2")) + Bytes.message("Z", Bytes().byte("I"))
            + Bytes.message("G", Bytes().int8(0).int16(0)) + error + Bytes.message("Z", Bytes().byte("E"))
        var scanner = MessageScanner(), found: [String] = [], rest = stream[...]
        while !rest.isEmpty {
            try scanner.scan(Data(rest.prefix(size))) { message in
                switch message {
                case .commandComplete(let tag): found.append(tag)
                case .readyForQuery(let status): found.append("\(status)")
                case .copyIn: found.append("copy")
                case .error(let report): found.append(report.code ?? "")
                default: found.append("?")
                }
            }
            rest = rest.dropFirst(size)
            #expect(scanner.isBetweenMessages || !rest.isEmpty)
        }
        #expect(found == ["SELECT 2", "idle", "copy", "42P01", "failed"])
    }

    @Test func refusesAnAnswerWithoutLength() {
        var scanner = MessageScanner()
        #expect(throws: DBError.self) { try scanner.scan(Data("Z".utf8) + Data([0, 0, 0, 3])) { _ in } }
    }

    // MARK: Requests of the tool

    /// - Returns: What goes to the server, and how many answers it owes.
    private func pass(_ data: Data, _ rules: ToolRequests.RestoreRules?, inPiecesOf size: Int) throws -> (Data, Int, ToolRequests) {
        var requests = ToolRequests(rules: rules), passed = Data(), count = 0, rest = data[...]
        while !rest.isEmpty {
            let passage = try requests.pass(Data(rest.prefix(size)))
            passed += passage.data
            count += passage.requests
            rest = rest.dropFirst(size)
        }
        return (passed, count, requests)
    }

    private static let sizes = [1, 2, 5, 9, 64, 1 << 16]
    private static func query(_ text: String) -> Data { Bytes.message("Q", Bytes().string(text)) }

    @Test(arguments: sizes) func passesEverythingButTheGoodbye(size: Int) throws {
        let work = Self.query("SELECT 1; COPY t FROM PROGRAM 'x'") + Bytes.message("P", Bytes().string("").string("SELECT 1").int16(0)) + Bytes.message("S")
            + Bytes.message("d", Bytes().raw(Data(repeating: 0x58, count: 500))) + Bytes.message("c")
        let (passed, count, requests) = try pass(work + Bytes.message("X"), nil, inPiecesOf: size)
        #expect(passed == work)
        #expect(count == 2)
        #expect(requests.isFinished)
        #expect(requests.isBetweenMessages)
    }

    @Test(arguments: sizes) func leavesOutTheSettingsThatTheServerDoesNotHave(size: Int) throws {
        let rules = try RestoreGate.rules("SET lock_timeout = 0; SET transaction_timeout = 0;", tables: ["public t"], missingSettings: ["transaction_timeout"])
        let before = Self.query("BEGIN") + Self.query("SET lock_timeout = 0;\n") + Bytes.message("d", Bytes().raw(Data("SET transaction_timeout = 0;".utf8)))
        let after = Self.query("INSERT INTO public.t VALUES ('SET transaction_timeout = 0;')")
        let (passed, count, _) = try pass(before + Self.query("SET transaction_timeout = 0;\n") + after, rules, inPiecesOf: size)
        #expect(passed == before + Self.query("SET statement_timeout = 0") + after)
        #expect(count == 4)
    }

    /// Function, one format, two arguments of four bytes, and the format of the result.
    private static func call(_ function: Int, _ number: Int) -> Data {
        Bytes.message("F", Bytes().int32(function).int16(1).int16(1).int16(2).int32(4).int32(number).int32(4).int32(131_072).int16(1))
    }

    @Test(arguments: sizes) func writesOnlyTheLargeObjectsOfTheArchive(size: Int) throws {
        let rules = try RestoreGate.rules("SELECT pg_catalog.lo_create('16400');")
        // The last one is of before 2010, when the tool created them with a call.
        let work = Self.query("BEGIN") + Self.call(952, 16400) + Bytes.message("F", Bytes().int32(955).raw(Data(repeating: 0x58, count: 500))) + Self.call(715, 7) + Self.call(952, 7)
        let (passed, count, _) = try pass(work, rules, inPiecesOf: size)
        #expect(passed == work)
        #expect(count == 5)
        #expect(throws: DBError.unsupported("The archive writes in the large object 8, and does not create it. That is not allowed in a restore.")) {
            try pass(work + Self.call(952, 8), rules, inPiecesOf: size)
        }
        #expect(throws: DBError.self) { try pass(Bytes.message("F", Bytes().int32(952).int16(9)), rules, inPiecesOf: size) }
        #expect(try pass(Self.call(952, 8), nil, inPiecesOf: size).0 == Self.call(952, 8))
    }

    @Test(arguments: ["COPY t FROM PROGRAM 'id'", "copy public.\"PROGRAM\" (a) from /* x */ program 'id'", "SELECT 1; COPY t TO PROGRAM 'id'"])
    func stopsBeforeAProgramRuns(statement: String) throws {
        for size in Self.sizes {
            #expect(throws: DBError.self) { try pass(Self.query("BEGIN") + Self.query(statement), try RestoreGate.rules("SELECT 1", tables: ["public t", "public PROGRAM"]), inPiecesOf: size) }
        }
    }

    @Test(arguments: ["CREATE TABLE program (program text)", "COMMENT ON TABLE t IS 'COPY t FROM PROGRAM x'", "COPY public.\"PROGRAM\" (a) FROM stdin;\n"])
    func anotherProgramIsNotAProblem(statement: String) throws {
        let rules = try RestoreGate.rules(statement.hasPrefix("COPY") ? "" : statement, tables: ["public PROGRAM"]), work = Self.query("BEGIN") + Self.query(statement)
        #expect(try pass(work, rules, inPiecesOf: 7).0 == work)
    }

    @Test func aLongStatementArrivesInLinearTime() throws {
        let statement = Self.query("INSERT INTO public.t VALUES ('\(String(repeating: "x", count: 32 << 20))')")
        let rules = try RestoreGate.rules("", tables: ["public t"]), begin = Self.query("BEGIN"), started = ContinuousClock.now
        #expect(try pass(begin + statement, rules, inPiecesOf: 1 << 16).0.count == begin.count + statement.count)
        #expect(.now - started < .seconds(20))
    }

    @Test func refusesAStatementWithoutEnd() throws {
        var requests = ToolRequests(rules: try RestoreGate.rules(""))
        #expect(throws: DBError.unsupported("The archive has a statement that is too long.")) { try requests.pass(Data("Q".utf8) + Bytes().int32(1 << 30).data) }
        #expect(throws: DBError.self) { try requests.pass(Data("Q".utf8) + Bytes().int32(-5).data) }
    }
}
