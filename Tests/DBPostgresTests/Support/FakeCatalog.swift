/// Answers in the shape that `pg_catalog` gives: `"char"` for codes, `{…}` for arrays, `1 2` for an `int2vector`, `t` and `f`.
enum FakeCatalog {
    struct Column: Sendable {
        var number: Int, name: String, type: String, oid: Int
        var isNotNull = false, isDomainNotNull = false
        var value: String?, identity = "", generated = "", collation: String?, comment: String?
    }

    private static func texts(_ count: Int) -> [FakeColumn] { (0..<count).map { FakeColumn("c\($0)", OID.text) } }

    static func relation(oid: Int, kind: String, persistence: String = "p", options: String? = nil, partitionKey: String? = nil, bound: String? = nil,
                         parents: String? = nil, comment: String? = nil) -> Reply {
        .rows(texts(9), [["\(oid)", "public", kind, persistence, options, partitionKey, bound, parents, comment]])
    }

    static func columns(_ columns: [Column]) -> Reply {
        var types = texts(11)
        (types[0].type, types[3].type, types[4].type, types[5].type) = (OID.int2, OID.oid, OID.bool, OID.bool)
        return .rows(types, columns.map { column in
            ["\(column.number)", column.name, column.type, "\(column.oid)", column.isNotNull ? "t" : "f", column.isDomainNotNull ? "t" : "f", column.value,
             column.identity, column.generated, column.collation, column.comment]
        })
    }

    static func constraints(_ rows: [[String?]]) -> Reply { .rows(texts(11), rows) }

    static func indexes(_ rows: [[String?]]) -> Reply {
        var types = texts(9)
        (types[2].type, types[3].type, types[6].type) = (OID.bool, OID.bool, 22)
        return .rows(types, rows)
    }

    static func objects(_ rows: [[String?]]) -> Reply {
        var types = texts(6)
        (types[3].type, types[4].type) = (OID.int8, OID.int8)
        return .rows(types, rows)
    }

    static func list(_ values: [String]) -> Reply { .rows(texts(1), values.map { [$0] }) }
    static func table(_ rows: [[String?]]) -> Reply { .rows(texts(rows.first?.count ?? 1), rows) }
}
