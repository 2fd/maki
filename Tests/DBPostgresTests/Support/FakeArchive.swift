import Foundation

/// A custom archive of `pg_dump` without compression, written by hand: the tool only makes one with a server. `pg_restore` itself reads it in
/// the tests, so a mistake here cannot hide.
struct FakeArchive: Sendable {
    struct Entry: Sendable {
        var kind: String, name: String
        var schema: String? = "public"
        var definition = "", drop = ""
        /// `COPY … FROM stdin` and its rows.
        var copy: String?, data: String?
        var owner = "ana"
        /// OID of its catalog and its own.
        var catalog = 0, oid = 0
        /// Large objects, by their number.
        var blobs: [Int: String] = [:]
        /// 2 is before the data, 3 is the data and 4 is after it. The archive says it, whatever the entry has. `nil` is what `pg_dump` writes.
        var section: Int?
        var hasData: Bool { data != nil || !blobs.isEmpty }
    }

    var format = 16
    var database = "shop"
    var server = "17.4", tool = "17.5 (Homebrew)"
    var entries: [Entry] = []

    static let preamble = [
        Entry(kind: "ENCODING", name: "ENCODING", schema: nil, definition: "SET client_encoding = 'UTF8';\n", owner: ""),
        Entry(kind: "STDSTRINGS", name: "STDSTRINGS", schema: nil, definition: "SET standard_conforming_strings = 'on';\n", owner: ""),
        Entry(kind: "SEARCHPATH", name: "SEARCHPATH", schema: nil, definition: "SELECT pg_catalog.set_config('search_path', '', false);\n", owner: ""),
    ]

    static func table(_ name: String, schema: String = "public", rows: String? = nil) -> [Entry] {
        let table = Entry(kind: "TABLE", name: name, schema: schema, definition: "CREATE TABLE \(schema).\(name) (\n    id integer\n);\n",
                          drop: "DROP TABLE \(schema).\(name);\n", catalog: 1259, oid: 16385)
        let data = rows.map { Entry(kind: "TABLE DATA", name: name, schema: schema, copy: "COPY \(schema).\(name) (id) FROM stdin;\n", data: $0, oid: 16385) }
        return [table] + [data].compactMap { $0 }
    }

    static let shop = FakeArchive(entries: preamble + table("users", rows: "1\n2\n") + table("orders", rows: "3\n") + [
        Entry(kind: "VIEW", name: "active users", definition: "CREATE VIEW public.\"active users\" AS\n SELECT 1;\n", drop: "DROP VIEW public.\"active users\";\n", catalog: 1259, oid: 16390),
        Entry(kind: "ACL", name: "TABLE users", definition: "GRANT SELECT ON TABLE public.users TO reader;\n"),
    ])

    /// Written twice, because the table of contents has the position of the data.
    var data: Data { encoded(positions: encoded(positions: [:]).positions).data }

    private func encoded(positions known: [Int: Int]) -> (data: Data, positions: [Int: Int]) {
        var out = Writer()
        out.raw(Data("PGDMP".utf8) + Data([1, UInt8(format), 0, 4, 8, 1]))
        if format >= 15 { out.raw(Data([0])) } else { out.int(0) }
        for part in [30, 15, 12, 1, 5, 124, 0] { out.int(part) }
        out.string(database)
        out.string(server)
        out.string(tool)
        out.int(entries.count)
        for (index, entry) in entries.enumerated() {
            out.int(index + 1)
            out.int(entry.hasData ? 1 : 0)
            out.string("\(entry.catalog)")
            out.string("\(entry.oid)")
            out.string(entry.name)
            out.string(entry.kind)
            out.int(entry.section ?? (entry.hasData ? 3 : 2))
            out.string(entry.definition)
            out.string(entry.drop)
            out.string(entry.copy)
            out.string(entry.schema)
            out.string(nil)
            if format >= 14 { out.string(nil) }
            if format >= 16 { out.int(entry.kind == "TABLE" ? 114 : 0) }
            out.string(entry.owner)
            out.string("false")
            out.string(nil)
            out.raw(Data([entry.hasData ? 2 : 3]))
            out.raw(withUnsafeBytes(of: Int64(known[index] ?? 0).littleEndian) { Data($0) })
        }
        var positions: [Int: Int] = [:]
        for (index, entry) in entries.enumerated() {
            guard entry.hasData else { continue }
            positions[index] = out.data.count
            guard let rows = entry.data else {
                out.raw(Data([3]))
                out.int(index + 1)
                for (number, content) in entry.blobs.sorted(by: { $0.key < $1.key }) {
                    out.int(number)
                    out.string(content)
                    out.int(0)
                }
                out.int(0)
                continue
            }
            out.raw(Data([1]))
            out.int(index + 1)
            if !rows.isEmpty { out.string(rows) }
            out.int(0)
        }
        return (out.data, positions)
    }

    private struct Writer {
        var data = Data()
        mutating func raw(_ bytes: Data) { data += bytes }
        /// A byte for the sign, and four from the lowest.
        mutating func int(_ value: Int) {
            data.append(value < 0 ? 1 : 0)
            withUnsafeBytes(of: UInt32(abs(value)).littleEndian) { data.append(contentsOf: $0) }
        }
        mutating func string(_ text: String?) {
            int(text?.utf8.count ?? -1)
            data += Data((text ?? "").utf8)
        }
    }
}
