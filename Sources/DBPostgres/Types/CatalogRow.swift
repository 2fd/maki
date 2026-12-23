import DBCore

/// A row of one of this module's own queries, read by position.
struct CatalogRow {
    let values: ResultRow

    private subscript(_ index: Int) -> DBValue { values.indices.contains(index) ? values[index] : .null }

    func text(_ index: Int) -> String? { self[index].displayText }
    func flag(_ index: Int) -> Bool { self[index] == .bool(true) }
    func integer(_ index: Int) -> Int? { text(index).flatMap { Int($0) } }
    func oid(_ index: Int) -> UInt32? { text(index).flatMap { UInt32($0) } }

    /// `{1,2}` of an array and `1 2` of an `int2vector`.
    func integers(_ index: Int) -> [Int] {
        (text(index) ?? "").split { !$0.isNumber && $0 != "-" }.compactMap { Int($0) }
    }
}
