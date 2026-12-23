/// One statement inside a longer text.
public struct SourceStatement: Sendable, Hashable {
    /// Without the terminator or the whitespace around it. Leading and trailing comments are kept.
    public let text: String
    /// UTF-16 offsets of `text` in the source.
    public let range: Range<Int>
}

public enum StatementSplitter {
    /// Statements in order; pieces with only whitespace and comments are left out.
    ///
    /// - SQL: top level semicolons. The bodies of routines stay whole: `BEGIN ATOMIC … END` for Postgres, `BEGIN … END` of triggers for
    ///   SQLite, and of anything else too for MySQL. There, `DELIMITER` lines work as in the `mysql` client and are not part of any statement.
    ///   For BigQuery every block stays whole, and what follows a `DECLARE` or a `CREATE TEMP` is one statement with it, because it only
    ///   means something in the same request.
    /// - Redis and Memcached: one command per line.
    /// - MongoDB: semicolons, or a new line that starts a new command. Comments after a command are left out.
    public static func split(_ text: String, language: QueryLanguage) -> [SourceStatement] {
        let units = Array(text.utf16)
        return extents(in: units, language: language).map { SourceStatement(text: units.text(in: $0.range), range: $0.range) }
    }

    /// The statement under a cursor. After a terminator, the statement that ends there wins while the cursor stays on
    /// its line; on blank lines between statements, the next one wins.
    public static func statement(at offset: Int, in text: String, language: QueryLanguage) -> SourceStatement? {
        let units = Array(text.utf16)
        let extents = extents(in: units, language: language)
        let next = extents.first { offset < $0.end }
        var match = next ?? extents.last
        if let next, offset < next.range.lowerBound, let previous = extents.last(where: { $0.end <= offset }),
           !units[previous.end..<offset].contains(where: \.isNewline) {
            match = previous
        }
        guard let match else { return nil }
        return SourceStatement(text: units.text(in: match.range), range: match.range)
    }

    struct Extent {
        var range: Range<Int>
        /// End of the terminator, or of the statement if it has none.
        var end: Int
        /// SQL: where the code starts, after the comments before it.
        var codeStart = 0
        var isTerminated = true
    }

    private static func extents(in units: [UInt16], language: QueryLanguage) -> [Extent] {
        switch language {
        case .sql(let dialect): SQLSplitter.extents(in: units, dialect: dialect)
        case .redis, .memcached: ConsoleLine.lines(in: units).map { Extent(range: $0, end: $0.upperBound) }
        case .mongo: MongoSplitter.extents(in: units)
        }
    }
}
