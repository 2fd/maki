import DBCore
import Foundation
import Testing
@testable import DBAgent

/// CLI-2, CLI-3
struct RenderingTests {
    private static let users = ResultSet(columns: [ResultColumn(name: "id", typeName: "int8", kind: .integer), ResultColumn(name: "name", typeName: "text", kind: .text)],
                                         rows: [[.int(1), .text("Ana")], [.int(2), .null]], commandTag: "SELECT 2", duration: .microseconds(12_345))

    private func render(_ results: ResultSet..., notes: [String] = [], as format: OutputFormat, isList: Bool = false) throws -> Rendering {
        try Rendering(AgentResult(results: results, notes: notes), as: format, isList: isList)
    }
    private func object(_ rendering: Rendering) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(rendering.output.utf8)) as? [String: Any])
    }

    // MARK: JSON

    @Test func jsonHasTheDocumentedShape() throws {
        #expect(try render(Self.users, as: .json).output == """
            {
              "columns": [{"name":"id","type":"int8"}, {"name":"name","type":"text"}],
              "rows": [
                {"id": 1, "name": "Ana"},
                {"id": 2, "name": null}
              ],
              "rowCount": 2,
              "truncated": false,
              "durationMs": 12.345,
              "command": "SELECT 2"
            }

            """)
    }

    @Test func aResultWithoutRowsIsStillWhole() throws {
        let write = ResultSet(affectedRows: 3, commandTag: "UPDATE 3", isTruncated: true, notices: ["careful\n\"now\""])
        let document = try object(render(write, as: .json))
        #expect((document["columns"] as? [Any])?.isEmpty == true && (document["rows"] as? [Any])?.isEmpty == true)
        #expect(document["rowCount"] as? Int == 0 && document["affectedRows"] as? Int == 3 && document["truncated"] as? Bool == true)
        #expect(document["command"] as? String == "UPDATE 3" && document["notices"] as? [String] == ["careful\n\"now\""])
    }

    @Test func columnsWithTheSameNameKeepTheirValues() throws {
        let names = ["id", "id", "id_2", "id", ""]
        let result = ResultSet(columns: names.map { ResultColumn(name: $0) }, rows: [[.int(1), .int(2), .int(3), .int(4), .int(5)]])
        let document = try object(render(result, as: .json))
        let keys = try #require(document["columns"] as? [[String: String]]).map { $0["name"] ?? "?" }
        #expect(keys == ["id", "id_3", "id_2", "id_4", ""])
        let row = try #require((document["rows"] as? [[String: Int]])?.first)
        #expect(keys.map { row[$0] } == [1, 2, 3, 4, 5])
        // The other formats have no keys to confuse.
        #expect(try render(result, as: .csv).output == "id,id,id_2,id,\"\"\r\n1,2,3,4,5\r\n")
    }

    @Test func manyColumnsWithOneNameAreNotSlow() throws {
        let result = ResultSet(columns: Array(repeating: ResultColumn(name: "a"), count: 20_000), rows: [])
        let start = ContinuousClock.now
        _ = try render(result, as: .json)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func numbersKeepEveryDigit() throws {
        let result = ResultSet(columns: [ResultColumn(name: "n")], rows: [[.uint(.max)], [.decimal("1.10")], [.double(.nan)], [.json(#"{"a": 9007199254740993}"#)]])
        let output = try render(result, as: .json).output
        #expect(output.contains(#"{"n": 18446744073709551615}"#) && output.contains(#"{"n": 1.10}"#) && output.contains(#"{"a":9007199254740993}"#))
        #expect((try object(render(result, as: .json))["rows"] as? [Any])?.count == 4)
    }

    @Test func documentsAreWhole() throws {
        let result = ResultSet(columns: [ResultColumn(name: "_id")], rows: [[.int(1)]], documents: [#"{"_id": 1, "tags": ["a", "b"]}"#])
        let rows = try #require(try object(render(result, as: .json))["rows"] as? [[String: Any]])
        #expect(rows.first?["tags"] as? [String] == ["a", "b"])
    }

    @Test func severalResultsAreAList() throws {
        let output = try render(Self.users, ResultSet(affectedRows: 1), as: .json).output
        let list = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]])
        #expect(list.map { $0["rowCount"] as? Int } == [2, 0])
        let one = try render(Self.users, as: .json, isList: true).output
        #expect((try JSONSerialization.jsonObject(with: Data(one.utf8)) as? [Any])?.count == 1)
        #expect(try render(as: .json).output == "[]\n")
    }

    /// The text is the same for a JSON reader, and a terminal has nothing to obey.
    @Test(arguments: [OutputFormat.json, .jsonl])
    func jsonIsFaithfulAndHasNoControlCharacters(_ format: OutputFormat) throws {
        let hostile = "a\u{1b}[2J\u{9b}31m\u{7f}\u{202e}\u{2028}\r\n\t\"\\ñ👩‍👩‍👧"
        let result = ResultSet(columns: [ResultColumn(name: hostile)], rows: [[.text(hostile)], [.json("[\"\u{9b}\u{7f}\u{202e}\"]")]], notices: [hostile])
        let output = try render(result, as: format).output
        #expect(!output.unicodeScalars.contains { ($0.properties.generalCategory == .control && $0 != "\n") || $0.properties.isBidiControl })
        let rows = try output.split(separator: "\n").filter { $0.contains("👩‍👩‍👧\":") }.map { line in
            let text = line.drop { $0 == " " }
            return try JSONSerialization.jsonObject(with: Data((text.hasSuffix(",") ? text.dropLast() : text).utf8)) as? [String: Any]
        }
        #expect(rows.count == 2)
        #expect(rows.first??[hostile] as? String == hostile)
        #expect(rows.last??[hostile] as? [String] == ["\u{9b}\u{7f}\u{202e}"])
    }

    // MARK: Other formats

    @Test func theTableHasNothingThatATerminalObeys() throws {
        let hostile = "x\u{1b}]0;title\u{7}\u{9b}2J\u{202e}\r\ny"
        let result = ResultSet(columns: [ResultColumn(name: hostile)], rows: [[.text(hostile)]], commandTag: hostile)
        let output = try render(result, result, as: .table).output
        #expect(!output.unicodeScalars.contains { ($0.properties.generalCategory == .control && $0 != "\n") || $0.properties.isBidiControl })
        #expect(output.contains(#"x\u{1b}]0;title\u{7}\u{9b}2J\u{202e}\r\ny"#))
    }

    @Test func tableOfOneResult() throws {
        let rendering = try render(Self.users, as: .table)
        #expect(rendering.output == "id | name\n---+-----\n 1 | Ana\n 2 | NULL\n")
        #expect(rendering.remarks == ["2 rows (12 ms)"])
    }

    @Test func csvKeepsTheExactText() throws {
        let result = ResultSet(columns: [ResultColumn(name: "a"), ResultColumn(name: "b")], rows: [[.text("x\u{1b},\"y\"\n"), .null], [.text(""), .text("=1+1")]])
        #expect(try render(result, as: .csv).output == "a,b\r\n\"x\u{1b},\"\"y\"\"\n\",\r\n\"\",=1+1\r\n")
    }

    @Test func severalResultsInTheOtherFormats() throws {
        let write = ResultSet(affectedRows: 1, commandTag: "DELETE 1")
        #expect(try render(Self.users, write, Self.users, as: .jsonl).output.split(separator: "\n").count == 4)
        #expect(try render(Self.users, Self.users, as: .csv).output == "id,name\r\n1,Ana\r\n2,\r\n\r\nid,name\r\n1,Ana\r\n2,\r\n")
        let table = try render(Self.users, write, as: .table)
        #expect(table.output.hasPrefix("SELECT 2:\nid | name\n") && table.output.hasSuffix("\n\nDELETE 1:\n"))
        #expect(table.remarks == ["Result 1: 2 rows (12 ms)", "Result 2: 1 row affected"])
    }

    /// SEC-4: whoever reads only the data in JSON still knows that a part is missing, and the rest find it in the standard error.
    @Test func whatIsMissingIsSaid() throws {
        var cut = Self.users
        cut.isTruncated = true
        cut.notices = ["be careful"]
        let note = "The result has more rows."
        #expect(try object(render(cut, notes: [note], as: .json))["truncated"] as? Bool == true)
        #expect(try render(cut, notes: [note], as: .json).remarks == [note])
        #expect(try render(cut, notes: [note], as: .csv).remarks == ["2 rows (12 ms)", "Notice: be careful", note])
    }

    // MARK: Connections and status

    @Test func connections() throws {
        let list = [AgentConnection(alias: "shop", name: "Shop, main", engine: .postgres, environment: .production, access: .readOnly),
                    AgentConnection(alias: "cache", name: "Cache", engine: .redis, environment: .local, access: AgentAccess(read: .allow, update: .ask))]
        #expect(try Rendering(list, as: .json).output == """
            [
              {"alias": "shop", "name": "Shop, main", "engine": "postgres", "service": "postgres", "environment": "production", "read": "ask", "update": "deny", "delete": "deny"},
              {"alias": "cache", "name": "Cache", "engine": "redis", "service": "redis", "environment": "local", "read": "allow", "update": "ask", "delete": "deny"}
            ]

            """)
        #expect(try Rendering(list, as: .csv).output.hasPrefix("alias,name,engine,service,environment,read,update,delete\r\nshop,\"Shop, main\",postgres,postgres,production,ask,deny,deny\r\n"))
        let none = try Rendering([AgentConnection](), as: .json)
        #expect(none.output == "[]\n" && none.remarks.count == 1)
    }

    /// LOCK-5
    @Test func status() throws {
        let status = AgentStatus(version: "0.1.0", isLocked: true, isPaused: false, pendingRequests: 2)
        #expect(try Rendering(status, as: .json).output == #"{"version": "0.1.0", "locked": true, "paused": false, "pendingRequests": 2}"# + "\n")
        #expect(try Rendering(status, as: .table).output.hasPrefix("version | locked | paused | pendingRequests\n"))
    }
}
