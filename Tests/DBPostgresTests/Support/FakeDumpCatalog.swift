import Foundation

/// What `pg_dump` 17 has to read to copy a database with one table: `public.users (id integer, name text)`. The rest of the catalog is empty.
enum FakeDumpCatalog {
    static let rows = [Data("1\tana\n".utf8), Data("2\t\\N\n".utf8)]

    static func answer(_ text: String) -> Reply {
        // The questions that this module asks before it starts the tool.
        if text.contains("count(CASE WHEN c.relkind") { return .rows([FakeColumn("a", 20), FakeColumn("b", 20), FakeColumn("c", 20)], [["1", "1", "0"]]) }
        if text.hasPrefix("WITH RECURSIVE chosen") { return FakeCatalog.table([["public", "users", "r"]]) }
        if text.hasPrefix("SELECT EXISTS") { return .rows([FakeColumn("exists", 16)], [["t"]]) }
        if text.hasPrefix("COPY public.users (id, name) TO stdout") { return .copyData(rows, tag: "COPY \(rows.count)") }
        guard ["SELECT", "EXECUTE", "WITH"].contains(where: text.hasPrefix) else { return .command(text.split(separator: " ").first.map(String.init) ?? "") }
        for (mark, rows) in answers where text.contains(mark) { return table(text, rows) }
        return table(text, [])
    }

    private static let answers: [(String, [[String: String]])] = [
        ("pg_catalog.pg_is_in_recovery()", [["pg_is_in_recovery": "f"]]),
        ("set_config('search_path'", [["set_config": ""]]),
        ("pg_catalog.current_schemas(false)", [["current_schemas": "{}"]]),
        ("FROM pg_subscription", [["count": "0"]]),
        ("FROM pg_catalog.pg_roles ORDER BY 1", [["oid": "10", "rolname": "ana"]]),
        ("FROM pg_namespace n", [["tableoid": "2615", "oid": "2200", "nspname": "public", "nspowner": "10"]]),
        ("FROM pg_class c\nLEFT JOIN pg_depend d", [[
            "tableoid": "1259", "oid": "16385", "relname": "users", "relnamespace": "2200", "relkind": "r", "reltype": "16387", "relowner": "10", "relchecks": "0",
            "relhasindex": "f", "relhasrules": "f", "relpages": "1", "relhastriggers": "f", "relpersistence": "p", "reloftype": "0", "foreignserver": "0",
            "relfrozenxid": "700", "tfrozenxid": "0", "toid": "0", "toastpages": "0", "relhasoids": "f", "relispopulated": "t", "relreplident": "d",
            "relrowsecurity": "f", "relforcerowsecurity": "f", "relminmxid": "1", "tminmxid": "0", "amname": "heap", "is_identity_sequence": "f", "ispartition": "f",
        ]]),
        ("pg_catalog.pg_attribute a ON (src.tbloid = a.attrelid)", [column(1, "id", "integer"), column(2, "name", "text")]),
        ("FROM pg_database", [[
            "tableoid": "1262", "oid": "16384", "datname": "app", "datdba": "10", "encoding": "UTF8", "datcollate": "C", "datctype": "C", "datfrozenxid": "700",
            "datminmxid": "1", "datlocprovider": "c", "datistemplate": "f", "datconnlimit": "-1",
        ]]),
        ("WHERE c.oid = '16385'", [["oid": "16385", "relname": "users"]]),
    ]

    private static func column(_ number: Int, _ name: String, _ type: String) -> [String: String] {
        ["attrelid": "16385", "attnum": "\(number)", "attname": name, "attstorage": "p", "typstorage": "p", "attnotnull": "f", "atthasdef": "f", "attisdropped": "f",
         "attlen": "4", "attalign": "i", "attislocal": "t", "atttypname": type, "attoptions": "", "attcollation": "0", "attfdwoptions": "", "attcompression": "",
         "attidentity": "", "attgenerated": ""]
    }

    /// The columns are the ones that the query asks for, in its order; what `rows` does not have is `NULL`.
    private static func table(_ query: String, _ rows: [[String: String]]) -> Reply {
        let names = names(in: query)
        return .rows(names.map { FakeColumn($0, 25) }, rows.map { row in names.map { row[$0] } })
    }

    private static func names(in query: String) -> [String] {
        var depth = 0, isQuoted = false, items = [""]
        for character in query.dropFirst("SELECT".count) {
            if character == "'" { isQuoted.toggle() }
            if !isQuoted, character == "(" || character == "[" { depth += 1 }
            if !isQuoted, character == ")" || character == "]" { depth -= 1 }
            if depth == 0, !isQuoted, character == "," { items.append("") } else { items[items.count - 1].append(character) }
            if depth == 0, !isQuoted, items[items.count - 1].hasSuffix("FROM ") { break }
        }
        return items.map { item in
            let words = item.split(whereSeparator: \.isWhitespace).filter { $0 != "FROM" }
            let last = words.last.map(String.init) ?? ""
            return String(last.prefix { $0 != "(" }.split(separator: ".").last ?? "").split(separator: ":").first.map(String.init) ?? ""
        }
    }
}
