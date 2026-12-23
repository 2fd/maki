import DBCore
import DBLanguage
import Foundation
import Testing

private let fragments: [String] = [
    "'", "'", "\"", "`", "\\", "$", "$$", "$a$", "/*", "*/", "/*!", "/*!50003 ", "/*!80000 ", "/*M!", "--", "-- ", "#", ";", ";", ";", ";\n", ";;", "\n", "\n", "\r", "\r\n", " ", "\t",
    "(", ")", ",", ".", "::", "+", "-", "@", "@@", "|", "*", "/", "=", ":=", "%", "<=>", "E'", "e'", "x'", "N'", "U&'", "_utf8'", "0x", "1", "1.", "1.e", "1e5", "..",
    "SELECT ", "FROM", "a", "b ", "é", "😀", "BEGIN ", "END", "ATOMIC ", "CASE ", "CREATE FUNCTION f ", "CREATE RULE ", "don\\'t", "''",
]
/// They change how the rest is read, or are not statements.
private let scriptFragments: [String] = [
    "DELIMITER $$\n", "DELIMITER ;;\n", "\nDELIMITER >;;\n", "<=>;;", ">;;", "\n  delimiter ;\n", "DELIMITER", "$$", ";;",
    "\\restrict a\n", "\\!", "\\.\n", "\n\\.\n", "\\.\r\n", "\n\\N", "source x\n",
    "COPY t FROM stdin;\n", "COPY t (a, \"b\") FROM STDIN;", "copy t from program 'x';", "\0", "SET standard_conforming_strings = off;", "RESET ALL;",
    "SET sql_mode='ANSI_QUOTES';", "SET sql_mode='NO_BACKSLASH_ESCAPES';", "/*!40101 SET @o=@@sql_mode, sql_mode='ANSI' */;", "SET sql_mode=@o;",
    "SET NAMES cp932;", "/*!80000 SET NAMES gbk */;", "SET NAMES utf8mb4;", "SET client_encoding = sjis;", "INSERT INTO t VALUES (1) ON CONFLICT DO UPDATE ",
]

private func randomText(_ generator: inout SplitMix, _ fragments: [String], upTo count: Int) -> String {
    (0..<Int.random(in: 0...count, using: &generator)).map { _ in fragments.randomElement(using: &generator)! }.joined()
}

private let chunkSizes = [1, 2, 3, 5, 8, 17, 33, 60, 100, 1_000]

private let samples: [(SQLDialect, String)] = [
    (.postgres, """
        \u{FEFF}-- header\r
        \\restrict abc
        SET standard_conforming_strings = off;
        SELECT 'a\\'; b', E'\\'', U&"é", $q$ ; $$ $q$ /* a /* ; */ b */;
        SET standard_conforming_strings TO on;
        CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT CASE 1 WHEN 1 THEN 2 END; END;
        COPY public."t;t" (a, b) FROM stdin;
        1\t\\N
        \\\\.
        \\.x
        \\.
        SELECT 'a'
          'b' ;; SELECT 1 +-+ 2 ->> 3
        """),
    (.mysql, """
        /*M!999999\\- enable the sandbox mode */\u{20}
        -- header
        /*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='ANSI_QUOTES,NO_BACKSLASH_ESCAPES' */;
        INSERT INTO "t\\" VALUES ('\\'),(x'41'),(0x4F),(1.5e3),(@@global.x); # ' ;
        SET sql_mode = @OLD_SQL_MODE;
        INSERT INTO t VALUES ('\\'; ', "é;", `a``;`);
        DELIMITER ;;
        CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN SET @a = 1 -- ;;
         ; END;;SELECT 2;;
        DELIMITER ;
        SELECT 1 <=> 2, a--b, a -- c
         ;
        source other.sql
        """),
]

@Suite struct ScriptFuzzTests {
    /// The size of the pieces that come from the disk changes nothing, also when the text is broken or too long.
    @Test(arguments: 0..<8) func piecesOfTheFileMakeNoDifference(seed: Int) throws {
        var generator = SplitMix(state: UInt64(seed) &+ 1_000)
        for _ in 0..<300 {
            let text = randomText(&generator, fragments + scriptFragments, upTo: 60)
            for dialect in [SQLDialect.postgres, .mysql] {
                let limit = Bool.random(using: &generator) ? Int.random(in: 1...120, using: &generator) : 1 << 20
                try expectSameItems(text, dialect, limit: limit, chunkSize: chunkSizes.randomElement(using: &generator)!)
            }
        }
    }

    @Test(arguments: samples.indices) func truncatedScripts(index: Int) throws {
        let (dialect, sample) = samples[index]
        let bytes = Data(sample.utf8)
        let whole = try ScriptContent(bytes, dialect)
        #expect(whole.error == nil)
        for end in bytes.indices {
            let cut = try ScriptContent(bytes.prefix(end), dialect)
            for chunkSize in [1, 7, 40] { #expect(try ScriptContent(bytes.prefix(end), dialect, chunkSize: chunkSize) == cut, "\(end)") }
            // Only the end can be different: a `\.x` that is cut looks like the end of the data.
            let same = cut.items.dropLast(cut.items.last == .copyEnd ? 2 : 1)
            #expect(same.elementsEqual(whole.items.prefix(same.count)), "\(end)")
        }
    }

    @Test func anyBytesGiveTheSameItems() throws {
        var generator = SplitMix(state: 3_000)
        for _ in 0..<600 {
            var bytes = Data(randomText(&generator, fragments + scriptFragments, upTo: 30).utf8)
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                bytes.insert(UInt8.random(in: 0...255, using: &generator), at: Int.random(in: 0...bytes.count, using: &generator))
            }
            for dialect in [SQLDialect.postgres, .mysql] {
                let expected = try ScriptContent(bytes, dialect)
                #expect(try ScriptContent(bytes, dialect, chunkSize: chunkSizes.randomElement(using: &generator)!) == expected, "\(Array(bytes))")
                for case .statement(let statement) in expected.items { _ = try? statement.text() }
            }
        }
    }

    /// The inspection is what the user approves, so it must have everything that the restore would stop at.
    @Test func theInspectionHasEveryRefusal() async throws {
        var generator = SplitMix(state: 4_000)
        var inspected = 0, refused = 0
        for _ in 0..<600 {
            let bytes = Data(randomText(&generator, fragments + scriptFragments.filter { $0 != "\0" }, upTo: 12).utf8)
            let file = try temporaryFile(bytes)
            defer { try? file.close() }
            for dialect in [SQLDialect.postgres, .mysql] {
                let content = try ScriptContent(bytes, dialect)
                do {
                    let inspection = try await SQLScriptInspector.inspect(DumpReader(file), dialect: dialect)
                    #expect(content.error == nil)
                    let refusals = content.items.compactMap(\.refusal)
                    #expect(inspection.refusals.isEmpty == refusals.isEmpty)
                    #expect(inspection.dump.warnings.starts(with: inspection.refusals))
                    inspected += 1
                    refused += refusals.isEmpty ? 0 : 1
                } catch let error as DBError {
                    #expect(content.error == error)
                }
            }
            _ = try? await SQLScriptInspector.inspect(DumpReader(file))
        }
        #expect(inspected > 200 && refused > 50)
    }

    /// Statements must be the ones that the editor finds: both use the same rules, but the reader never has the whole text.
    @Test(arguments: 0..<4) func agreesWithTheEditor(seed: Int) throws {
        var generator = SplitMix(state: UInt64(seed) &+ 2_000)
        var compared = 0
        for _ in 0..<800 {
            var text = randomText(&generator, fragments + ["\nDELIMITER $$\n", "\nDELIMITER >;;\n", "<=>;;", "$$", "\nDELIMITER ;\n"], upTo: 40)
            for dialect in [SQLDialect.postgres, .mysql] {
                if dialect == .postgres { text = text.replacing("DELIMITER", with: "D") }
                // `--` starts a comment at the end of a text, but not before the terminator.
                if dialect == .mysql, text.contains("--;") || text.contains("--$$") { continue }
                let content = try ScriptContent(Data(text.utf8), dialect, chunkSize: chunkSizes.randomElement(using: &generator)!)
                var statements: [String] = [], hasCommands = false
                for item in content.items {
                    switch Piece(item) {
                    case .statement(let statement): statements.append(statement)
                    case .command("DELIMITER"): break
                    default: hasCommands = true
                    }
                }
                if hasCommands { continue }
                let expected = StatementSplitter.split(text, language: .sql(dialect)).map { withoutLeadingComments($0.text, dialect) }
                // The editor also shows what comes after the place where a script cannot be read.
                #expect(statements.elementsEqual(content.error == nil ? expected[...] : expected.prefix(statements.count)), "\(text.debugDescription)")
                compared += 1
            }
        }
        #expect(compared > 500)
    }

    private func withoutLeadingComments(_ text: String, _ dialect: SQLDialect) -> String {
        SQLLexer.tokenize(text, dialect: dialect).drop(while: \.isTrivia).map(\.text).joined()
    }

    private func expectSameItems(_ text: String, _ dialect: SQLDialect, limit: Int, chunkSize: Int) throws {
        let bytes = Data(text.utf8)
        let expected = try ScriptContent(bytes, dialect, statementLimit: limit)
        let content = try ScriptContent(bytes, dialect, statementLimit: limit, chunkSize: chunkSize)
        #expect(content == expected, "\(dialect) \(limit) \(chunkSize) \(text.debugDescription)")
        for item in expected.items {
            switch item {
            case .statement(let statement), .copy(let statement):
                #expect(statement.bytes.count <= limit)
                #expect(bytes[Int(statement.offset)...].starts(with: statement.bytes), "\(text.debugDescription)")
                #expect(statement.line == 1 + bytes.prefix(Int(statement.offset)).count { $0 == 0x0A }, "\(text.debugDescription)")
                #expect(!statement.summary.isEmpty)
            case .clientCommand(let command):
                #expect(command.line == 1 + bytes.prefix(Int(command.offset)).count { $0 == 0x0A }, "\(text.debugDescription)")
            case .copyData, .copyEnd: break
            }
        }
    }
}
