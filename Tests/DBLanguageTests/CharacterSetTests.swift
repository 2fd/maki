import DBCore
import DBLanguage
import Foundation
import Testing

/// Files for MySQL in a character set where the second byte of a character can be a backslash or a backtick. `mysqldump` does not escape it.
@Suite struct CharacterSetTests {
    /// 表 and ソ in Shift JIS, 功 and 誠 in Big5 and GBK: all of them end in 0x5C.
    private static let characters: [(set: String, bytes: [UInt8])] = [
        ("cp932", [0x95, 0x5C]), ("cp932", [0x83, 0x5C]), ("sjis", [0x95, 0x5C]), ("sjis", [0xE0, 0x5C]), ("big5", [0xA5, 0x5C]), ("gbk", [0xD5, 0x5C]), ("gb18030", [0x81, 0x5C]),
    ]

    private func statements(_ parts: [any Sequence<UInt8>], chunkSize: Int = 1 << 18) throws -> [Data] {
        let content = try ScriptContent(parts.reduce(into: Data()) { $0.append(contentsOf: Array($1)) }, .mysql, chunkSize: chunkSize)
        #expect(content.error == nil)
        #expect(content.items.allSatisfy { $0.refusal == nil })
        return content.items.compactMap { if case .statement(let statement) = $0 { statement.bytes } else { nil } }
    }

    @Test(arguments: characters.indices) func aCharacterThatEndsInABackslashEscapesNothing(index: Int) throws {
        let (set, bytes) = Self.characters[index]
        for setting in ["/*!40101 SET NAMES \(set) */;", "SET NAMES '\(set.uppercased())' COLLATE \(set)_bin;", "SET CHARACTER SET \(set);", "SET @a = 1, SESSION character_set_client = \(set);",
                        "/*!50003 SET character_set_client  = \(set) */ ;", "SET @@session.character_set_client := '\(set)';", "SET NAMES \(set); SET sql_mode = 'ANSI';",
                        "SET NAMES `\(set)`;", "SET CHAR SET \(set);", "SET @@session . character_set_client = \(set);", "SET @@local. character_set_client = \(set);",
                        "SET @x = '\(set)'; SET character_set_client = @x;", "SET @x = '\(set)', @y = @x; SET @@character_set_client = @y;", "SET NAMES \(set); SET character_set_client = @@character_set_client;"] {
            let count = setting.split(separator: ";").count
            for chunkSize in [1, 7, 1 << 18] {
                let read = try statements([setting.utf8, "INSERT INTO `t` VALUES (1,'".utf8, bytes, "'),(2,'x;'); SELECT '".utf8, bytes, bytes, "\\'', 1; SELECT ".utf8, bytes, "; SELECT 2;".utf8],
                                          chunkSize: chunkSize)
                #expect(read.count == count + 4, "\(setting)")
                #expect(read[count] == Data("INSERT INTO `t` VALUES (1,'".utf8) + bytes + Data("'),(2,'x;')".utf8))
            }
        }
    }

    /// チ ends in a backtick.
    @Test func aCharacterThatEndsInABacktickClosesNoName() throws {
        let name: [UInt8] = [0x83, 0x60, 0x81, 0x5B, 0x83, 0x80]
        let read = try statements(["SET NAMES cp932; INSERT INTO `".utf8, name, "` VALUES (1); INSERT INTO `t` VALUES ('`');".utf8])
        #expect(read.count == 3 && read[1] == Data("INSERT INTO `".utf8) + name + Data("` VALUES (1)".utf8))
    }

    /// The first byte of a pair is only what it seems when the one after it can follow it.
    @Test func otherBytesAreWhatTheyAre() throws {
        let start = "SET NAMES cp932; SELECT '".utf8
        // A whole character, and then a real escape.
        #expect(try statements([start, [0x82, 0xA0] as [UInt8], "\\'; SELECT 1;'; SELECT 2;".utf8]).count == 3)
        // A character of one byte.
        #expect(try statements([start, [0xB1] as [UInt8], "\\'; SELECT 1;'; SELECT 2;".utf8]).count == 3)
        #expect(try statements([start, [0x95] as [UInt8], "'; SELECT 1; SELECT 2;".utf8]).count == 4)
    }

    @Test(arguments: [
        "", "SET NAMES utf8mb4;", "SET NAMES cp932; SET NAMES utf8mb4;", "SET NAMES gbk; SET NAMES DEFAULT;", "SET character_set_results = cp932;", "SET GLOBAL character_set_client = cp932;",
        "SET @a = 'cp932';", "SET @saved = @@character_set_client; SET character_set_client = big5; SET character_set_client = @saved;",
        "SET @a = 'cp932'; SET @a = 'utf8mb4'; SET character_set_client = @a;", "SET @@global . character_set_client = cp932;",
    ]) func anotherCharacterSetKeepsTheEscapes(settings: String) throws {
        let read = try statements([settings.utf8, "SELECT '".utf8, [0xC3, 0x95, 0x5C] as [UInt8], "'; SELECT 1;'; SELECT 2;".utf8])
        #expect(read.count == settings.split(separator: ";").count + 2)
    }

    @Test func savesTheCharacterSetInAVariable() throws {
        let start = "SET NAMES cp932; SET @saved = @@character_set_client, @mode = @@sql_mode; SET character_set_client = utf8mb4; SET sql_mode = @mode;"
        #expect(try statements([start.utf8, "SELECT '".utf8, [0x95, 0x5C] as [UInt8], "'; SELECT 1;'; SELECT 2;".utf8]).count == 6)
        #expect(try statements([start.utf8, "SET character_set_client = @saved; SELECT '".utf8, [0x95, 0x5C] as [UInt8], "'; SELECT 1; SELECT 2;".utf8]).count == 8)
    }

    /// A file can have more variables than anybody follows, and then nobody says that it knows them.
    @Test func manyVariablesHideNothing() async throws {
        let text = (0..<200).map { "SET @v\($0) = 1;\n" }.joined() + "SET @x = 'gbk';\nSET character_set_client = @x;\n"
        let file = try temporaryFile(Data(text.utf8))
        defer { try? file.close() }
        #expect(try await SQLScriptInspector.inspect(DumpReader(file), dialect: .mysql).dump.warnings
            == ["Line 202: SET character_set_client uses an expression, so this app may not read the rest of the file as the server does."])
    }

    @Test func theInspectionSeesWhatFollows() async throws {
        let file = try temporaryFile(Data("/*!40101 SET NAMES cp932 */;\nINSERT INTO `t` VALUES ('".utf8) + [0x95, 0x5C] + Data("');\nDROP TABLE users; -- ');\n".utf8))
        defer { try? file.close() }
        let inspection = try await SQLScriptInspector.inspect(DumpReader(file))
        #expect(inspection.dump.isDestructive && inspection.dump.engine == .mysql)
        #expect(inspection.dump.warnings.first == "Line 3: DROP TABLE users deletes it, and the file does not create it again.")
    }
}
