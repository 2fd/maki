/// What SQLite does with a value that a column gets, from the type that its table declares.
/// https://www.sqlite.org/datatype3.html#determination_of_column_affinity
enum SQLiteAffinity {
    case integer, text, real, numeric
    /// The value stays as it is. Its class matters then: the text `5` is not the number 5.
    case none

    /// The order of the rules is part of them: `FLOATING POINT` is an integer, and `STRING` is a number.
    init(typeName: String) {
        let name = typeName.uppercased()
        func has(_ fragments: String...) -> Bool { fragments.contains { name.contains($0) } }
        self = if has("INT") { .integer } else if has("CHAR", "CLOB", "TEXT") { .text } else if name.isEmpty || has("BLOB") || name == "ANY" { .none } else if has("REAL", "FLOA", "DOUB") { .real } else { .numeric }
    }
}
