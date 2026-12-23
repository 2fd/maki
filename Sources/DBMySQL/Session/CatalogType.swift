import DBCore

/// Reads the types and defaults that `information_schema` describes as text.
enum CatalogType {
    static func kind(_ dataType: String) -> ValueKind {
        switch dataType {
        case "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "year": .integer
        case "decimal", "numeric", "float", "double", "real": .decimal
        case "date", "datetime", "timestamp", "time": .temporal
        case "json": .json
        case "enum", "set": .enumeration
        case "uuid": .uuid
        case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob", "vector", "geometry", "point", "linestring", "polygon", "multipoint",
             "multilinestring", "multipolygon", "geometrycollection", "geomcollection": .binary
        case "char", "varchar", "tinytext", "text", "mediumtext", "longtext": .text
        default: .other
        }
    }

    /// `enum('a','it''s')` → `a`, `it's`
    static func enumValues(_ columnType: String) -> [String] {
        var values: [String] = []
        var current: String.UnicodeScalarView?
        var scalars = columnType.unicodeScalars.makeIterator()
        var pending = scalars.next()
        while let scalar = pending {
            pending = scalars.next()
            guard var value = current else {
                if scalar == "'" { current = .init() }
                continue
            }
            if scalar == "'", pending != "'" {
                values.append(String(value))
                current = nil
                continue
            }
            if scalar == "'" {
                pending = scalars.next()
                value.append(scalar)
            } else if scalar == "\\", let escaped = pending {
                pending = scalars.next()
                value.append(escaped == "n" ? "\n" : escaped == "r" ? "\r" : escaped == "0" ? "\0" : escaped)
            } else {
                value.append(scalar)
            }
            current = value
        }
        return values
    }

    /// MariaDB writes defaults as SQL: `'text'`, `current_timestamp()` and `NULL`. MySQL gives the text of literals.
    static func mariaDBDefault(_ expression: String) -> String? {
        if expression == "NULL" { return nil }
        guard expression.hasPrefix("'") else { return expression }
        let values = enumValues(expression)
        return values.count == 1 ? values[0] : expression
    }
}
