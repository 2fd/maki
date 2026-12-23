import DBCore
import DBLanguage
import Foundation
import Testing

/// Files that are cut, are not SQL, or try to take too much time or memory.
@Suite struct BrokenScriptTests {
    @Test(arguments: [
        (SQLDialect.postgres, "SELECT 1;\n\n SELECT\n 'a\nb;", "The file is cut: the string that starts in line 4 never ends."),
        (.postgres, "SELECT $x$ a $y$;", "The file is cut: the string that starts in line 1 never ends."),
        (.postgres, "\nSELECT \"a;", "The file is cut: the name in quotes that starts in line 2 never ends."),
        (.postgres, "SELECT 1; /* a /* b */;", "The file is cut: the comment that starts in line 1 never ends."),
        (.mysql, "SELECT 'a\\';", "The file is cut: the string that starts in line 1 never ends."),
        (.mysql, "\n\n/*!50003 SELECT 1", "The file is cut: the comment that starts in line 3 never ends."),
        (.postgres, "COPY t FROM stdin;\na\n\\N\n", "The file is cut: the data of the COPY in line 1 never ends."),
        (.postgres, "\nCOPY t FROM stdin;", "The file is cut: the data of the COPY in line 2 never ends."),
        (.postgres, "COPY t FROM stdin", "The file is cut: the data of the COPY in line 1 never ends."),
        (.postgres, "COPY t FROM stdin; SELECT 1;\na\n\\.\n", "Line 1 has something else after COPY … FROM stdin."),
        (.postgres, "SELECT 1;\nSELECT 'a\0b';", "Line 2 has a zero byte, so the file is not SQL text."),
        (.postgres, "SELECT 1;\n\n\0", "Line 3 has a zero byte, so the file is not SQL text."),
        (.mysql, "SELECT 1; -- a\0\n", "Line 1 has a zero byte, so the file is not SQL text."),
        (.mysql, "SELECT `a\0`;", "Line 1 has a zero byte, so the file is not SQL text."),
    ]) func explainsWhatIsBroken(dialect: SQLDialect, text: String, message: String) throws {
        #expect(try readError(text, dialect) == message)
    }

    @Test func explainsUTF16() throws {
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let content = try ScriptContent(try #require("\u{FEFF}SELECT 1;".data(using: encoding)), .postgres)
            #expect(content.error == .file("The file is in UTF-16, maybe because PowerShell wrote it. Convert it to UTF-8."))
        }
    }

    @Test func anEmptyFileHasNothing() throws {
        for text in ["", "\u{FEFF}", "\n \n", "-- only a comment", ";;;", "/* a */;"] {
            #expect(try read(text, .postgres).isEmpty, "\(text.debugDescription)")
            #expect(try read(text, .mysql).isEmpty, "\(text.debugDescription)")
        }
    }

    @Test func limitsTheLengthOfAStatement() throws {
        func error(_ text: String, _ limit: Int) throws -> DBError? { try ScriptContent(Data(text.utf8), .mysql, statementLimit: limit).error }
        let tooLong = DBError.file("Line 2 starts a statement or a comment longer than 10 bytes, which is the most that this app reads.")
        #expect(try error("SELECT 1;\nSELECT 22;", 10) == nil)
        #expect(try error("SELECT 1;\nSELECT 333;", 10) == tooLong)
        #expect(try error("SELECT 1;\n-- 4567890\n", 10) == nil)
        #expect(try error("SELECT 1;\n-- 45678901\n", 10) == tooLong)
        // The comments and the blank lines before a statement are not part of it.
        #expect(try error("-- 4567\n-- 4567\n\n\n\n\n\n\n\n\n\n\nSELECT 1;", 10) == nil)
    }

    @Test func anErrorIsForEver() throws {
        try withFile(Data("SELECT 1; SELECT 'a".utf8)) { input in
            var script = try SQLScriptReader(input, dialect: .postgres)
            #expect(try script.next() != nil)
            for _ in 0..<3 { #expect(throws: DBError.file("The file is cut: the string that starts in line 1 never ends.")) { _ = try script.next() } }
        }
    }

    @Test func stopsWhenItsTaskIsCancelled() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ScriptContent(Data("SELECT 1;".utf8), .postgres).error
        }
        #expect(try await task.value == .cancelled)
    }

    // MARK: Size

    /// Inputs that make a careless reader quadratic.
    @Test(arguments: ["'a'\n", "$a", "$a$ $", "+", "*+", "/*!", "/**/", "--\n", "\\a\n", ";", "a$$", "a;", "DELIMITER $$\n", "DELIMITER a", "((", "'a'\n--\n",
                      "\n", "x.", "CREATE FUNCTION BEGIN ", "COPY t FROM stdin;\n\\.\n", "INSERT INTO t VALUES (f(1));", "@@a$$", "/*!a*/",
                      "/*!50000 a*/", "/*M! /*", "/*!50000 /*!50001 a*/", "CREATE FUNCTION f() BEGIN ATOMIC ;", "SET NAMES gbk$$", "é"])
    func repeatedInputIsLinear(fragment: String) throws {
        let bytes = Data("DELIMITER $$\n".utf8) + Data(String(repeating: fragment, count: 300_000 / fragment.utf8.count).utf8)
        let elapsed = try ContinuousClock().measure {
            for dialect in [SQLDialect.postgres, .mysql] { _ = try ScriptContent(bytes, dialect) }
        }
        #expect(elapsed < .seconds(20), "\(fragment.debugDescription) took \(elapsed)")
    }

    @Test func aBigCopyDoesNotStayInMemory() throws {
        let row = Data("1\tsome text\t\\N\n".utf8)
        var block = Data()
        while block.count < 1 << 20 { block.append(row) }
        let blocks = 400
        let file = try temporaryFile(Data("COPY t FROM stdin;\n".utf8))
        defer { try? file.close() }
        for _ in 0..<blocks { try file.writeAll(block) }
        try file.writeAll("\\.\nSELECT 1;\n".utf8)

        let before = peakMemory()
        var script = try SQLScriptReader(DumpReader(file), dialect: .postgres)
        var bytes = 0, lastLine = 0
        while let item = try script.next() {
            switch item {
            case .copyData(let data): bytes += data.count
            case .statement(let statement): lastLine = statement.line
            default: break
            }
        }
        #expect(bytes == blocks * block.count)
        #expect(lastLine == blocks * block.count / row.count + 3)
        // The other tests share the process, so this only finds a reader that keeps the data.
        #expect(peakMemory() - before < 200 << 20)
    }

    private func peakMemory() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_maxrss
    }
}
