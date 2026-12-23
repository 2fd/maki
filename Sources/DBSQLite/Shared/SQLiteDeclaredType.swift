import DBCore

/// What the declaration of a column suggests about its values. In SQLite any column can have any value, unless its table is `STRICT`, so this
/// is only for the alignment, the editors and the filters. A value has the type that it was stored with.
///
/// https://www.sqlite.org/datatype3.html#determination_of_column_affinity
public enum SQLiteDeclaredType {
    /// - Parameter declaration: As in `CREATE TABLE`, such as `VARCHAR(20)`. Empty if there is none.
    public static func kind(_ declaration: String) -> ValueKind {
        let name = String(decoding: declaration.utf8.map { $0 >= 0x61 && $0 <= 0x7A ? $0 & ~0x20 : $0 }, as: UTF8.self)
        func has(_ parts: String...) -> Bool { parts.contains { name.contains($0) } }
        // The order is the one of SQLite, so `POINT` is an integer. These two have no rule there, and people use them for something else.
        if has("BOOL") { return .boolean }
        if name == "JSON" { return .json }
        if has("INT") { return .integer }
        if has("CHAR", "CLOB", "TEXT") { return .text }
        if has("BLOB") { return .binary }
        if has("REAL", "FLOA", "DOUB", "DEC", "NUMERIC", "NUMBER", "MONEY", "CURRENCY") { return .decimal }
        if has("DATE", "TIME") { return .temporal }
        return .other
    }

    /// Of a column of a result that comes from no table: what all of its values are.
    public static func kind(of values: some Sequence<DBValue>) -> ValueKind {
        var kind: ValueKind?
        for value in values {
            let next: ValueKind
            switch value {
            case .null: continue
            case .int, .uint: next = .integer
            case .double, .decimal: next = .decimal
            case .bool: next = .boolean
            case .text: next = .text
            case .bytes: next = .binary
            case .temporal: next = .temporal
            case .json: next = .json
            }
            switch (kind, next) {
            case (nil, _), (next, _): kind = next
            case (.integer, .decimal), (.decimal, .integer): kind = .decimal
            default: return .other
            }
        }
        return kind ?? .other
    }
}
