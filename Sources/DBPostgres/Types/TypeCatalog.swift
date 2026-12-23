import DBCore
import Foundation

struct PostgresType: Sendable, Hashable {
    var name: String
    var kind: ValueKind
    var reading: ValueReading
    /// The enum behind the type: itself, or the base of a domain.
    var enumOID: UInt32?
}

/// Types by OID. The built-in ones never change; the rest (enums, domains, arrays, extensions) are looked up once in `pg_type`.
struct TypeCatalog {
    private var known = Self.builtIn
    /// Domains whose base was not known when they were learnt.
    private var domains: [UInt32: (name: String, base: UInt32)] = [:]

    static let unknown = PostgresType(name: "", kind: .other, reading: .text)

    subscript(_ oid: UInt32) -> PostgresType? { known[oid] }

    /// The OIDs that the next `lookupQuery` must ask for, including the bases of domains.
    func missing(_ oids: some Sequence<UInt32>) -> Set<UInt32> {
        Set(oids.map { domains[$0]?.base ?? $0 }.filter { known[$0] == nil && $0 != 0 })
    }

    static func lookupQuery(_ oids: Set<UInt32>) -> String {
        """
        SELECT t.oid, t.typname, t.typtype, t.typcategory, t.typbasetype FROM pg_catalog.pg_type t \
        WHERE t.oid IN (\(CatalogQueries.list(oids)))
        """
    }

    /// Takes the answer to `lookupQuery(asked)`. Types that no longer exist are remembered as unknown, so that they are not
    /// looked up again.
    mutating func learn(_ rows: [CatalogRow], asked: Set<UInt32>) {
        for row in rows {
            guard let oid = row.oid(0), let name = row.text(1), known[oid] == nil else { continue }
            switch (row.text(2), row.text(3)) {
            case ("d", _): domains[oid] = (name, row.oid(4) ?? 0)
            case ("e", _): known[oid] = PostgresType(name: name, kind: .enumeration, reading: .text, enumOID: oid)
            case (_, "A"):
                let element = name.hasPrefix("_") ? "\(name.dropFirst())[]" : name
                known[oid] = PostgresType(name: element, kind: .array, reading: .text)
            case (_, "S"): known[oid] = PostgresType(name: name, kind: .text, reading: .text)
            default: known[oid] = PostgresType(name: name, kind: .other, reading: .text)
            }
        }
        for oid in asked where known[oid] == nil && domains[oid] == nil { known[oid] = Self.unknown }
        resolveDomains()
    }

    /// Domains can be built on domains, so one pass may not be enough.
    private mutating func resolveDomains() {
        var isProgressing = true
        while isProgressing {
            isProgressing = false
            for (oid, domain) in domains {
                guard var type = known[domain.base] ?? (domain.base == 0 ? Self.unknown : nil) else { continue }
                type.name = domain.name
                known[oid] = type
                domains[oid] = nil
                isProgressing = true
            }
        }
    }

    func column(_ field: FieldDescription) -> ResultColumn {
        guard !field.isBinary else { return ResultColumn(name: field.name, typeName: known[field.typeOID]?.name ?? "", kind: .binary) }
        let type = known[field.typeOID] ?? Self.unknown
        return ResultColumn(name: field.name, typeName: type.name + Self.modifier(field), kind: type.kind)
    }

    /// The part in parentheses of `varchar(255)` or `numeric(10,2)`, as `format_type` prints it.
    private static func modifier(_ field: FieldDescription) -> String {
        let value = field.typeModifier
        switch field.typeOID {
        case 1042, 1043: return value > 4 ? "(\(value - 4))" : ""
        case 1560, 1562: return value > 0 ? "(\(value))" : ""
        case 1083, 1114, 1184, 1266: return (0...6).contains(value) ? "(\(value))" : ""
        case 1700:
            guard value >= 4 else { return "" }
            // The scale has 11 bits with sign since PostgreSQL 15.
            let scale = (((value - 4) & 0x7FF) ^ 1024) - 1024
            return "(\(((value - 4) >> 16) & 0xFFFF),\(scale))"
        default: return ""
        }
    }

    // MARK: Built-in types

    /// From `src/include/catalog/pg_type.dat` of PostgreSQL. The names of arrays follow their element.
    private static let builtIn: [UInt32: PostgresType] = {
        var types: [UInt32: PostgresType] = [:]
        func add(_ kind: ValueKind, _ reading: ValueReading, _ entries: [(oid: UInt32, array: UInt32, name: String)]) {
            for entry in entries {
                types[entry.oid] = PostgresType(name: entry.name, kind: kind, reading: reading)
                if entry.array != 0 { types[entry.array] = PostgresType(name: "\(entry.name)[]", kind: .array, reading: .text) }
            }
        }
        add(.boolean, .boolean, [(16, 1000, "bool")])
        add(.binary, .binary, [(17, 1001, "bytea")])
        add(.integer, .integer, [(20, 1016, "int8"), (21, 1005, "int2"), (23, 1007, "int4"), (26, 1028, "oid")])
        add(.decimal, .number, [(700, 1021, "float4"), (701, 1022, "float8"), (1700, 1231, "numeric")])
        // Printed with a currency symbol, so it is not a number for the exporters.
        add(.decimal, .text, [(790, 791, "money")])
        add(.text, .text, [(18, 1002, "char"), (19, 1003, "name"), (25, 1009, "text"), (1042, 1014, "bpchar"), (1043, 1015, "varchar"),
                           (142, 143, "xml"), (705, 0, "unknown"), (2275, 1263, "cstring")])
        add(.temporal, .temporal, [(1082, 1182, "date"), (1083, 1183, "time"), (1266, 1270, "timetz"), (1114, 1115, "timestamp"),
                                   (1184, 1185, "timestamptz"), (1186, 1187, "interval")])
        add(.json, .json, [(114, 199, "json"), (3802, 3807, "jsonb")])
        add(.uuid, .text, [(2950, 2951, "uuid")])
        add(.other, .text, [(1560, 1561, "bit"), (1562, 1563, "varbit"), (869, 1041, "inet"), (650, 651, "cidr"), (829, 1040, "macaddr"),
                            (774, 775, "macaddr8"), (24, 1008, "regproc"), (2205, 2210, "regclass"), (2206, 2211, "regtype"),
                            (28, 1011, "xid"), (29, 1012, "cid"), (27, 1010, "tid"), (5069, 271, "xid8"), (22, 1006, "int2vector"),
                            (30, 1013, "oidvector"), (1033, 1034, "aclitem"), (194, 0, "pg_node_tree"), (3220, 3221, "pg_lsn"),
                            (600, 1017, "point"), (601, 1018, "lseg"), (602, 1019, "path"), (603, 1020, "box"), (604, 1027, "polygon"),
                            (628, 629, "line"), (718, 719, "circle"), (3614, 3643, "tsvector"), (3615, 3645, "tsquery"),
                            (4072, 4073, "jsonpath"), (2278, 0, "void"), (2249, 2287, "record"), (3904, 3905, "int4range"),
                            (3926, 3927, "int8range"), (3906, 3907, "numrange"), (3908, 3909, "tsrange"), (3910, 3911, "tstzrange"),
                            (3912, 3913, "daterange")])
        return types
    }()
}
