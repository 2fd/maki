import Foundation

/// `COPY … FROM stdin`, or an `INSERT` of literals: what `pg_dump` writes to fill a table. Nothing that could run anything else is one:
/// neither a function, nor a query, nor a second statement.
struct RowStatement {
    /// `nil` if it only says the name.
    let schema: [UInt8]?
    let name: [UInt8]
    let isInsert: Bool
    /// Of both.
    private let place: Range<Int>

    /// - Parameter hasStandardStrings: Otherwise, a backslash is an escape in every string.
    init?(_ text: Data, hasStandardStrings: Bool) {
        // An `INSERT` can have hundreds of megabytes, so it is read in place.
        let found = text.withUnsafeBytes { bytes in
            var scanner = RowScanner(bytes: bytes, hasStandardStrings: hasStandardStrings)
            return scanner.copy().map { ($0, false) } ?? scanner.insert().map { ($0, true) }
        }
        // The server cuts a longer name, and what is left can be another table.
        guard let (table, isInsert) = found, table.name.count <= WrittenName.maximumLength, table.schema?.count ?? 0 <= WrittenName.maximumLength else { return nil }
        (schema, name, place, self.isInsert) = (table.schema, table.name, table.place, isInsert)
    }

    /// The same one for exactly this table, whatever the server thinks of a name without a schema.
    /// - Parameter text: The statement.
    func text(_ text: Data, for table: TableName) -> Data {
        let start = text.startIndex + place.lowerBound, end = text.startIndex + place.upperBound
        return text[..<start] + Self.quoted(table.schema) + Data(".".utf8) + Self.quoted(table.name) + text[end...]
    }

    private static func quoted(_ name: [UInt8]) -> Data {
        let mark = UInt8(ascii: "\"")
        return Data([mark] + name.flatMap { $0 == mark ? [mark, mark] : [$0] } + [mark])
    }
}

/// The name of a table in a statement, as the server reads it.
struct WrittenName {
    /// In bytes, for a server as it comes.
    static let maximumLength = 63

    let schema: [UInt8]?
    let name: [UInt8]
    fileprivate let place: Range<Int>

    fileprivate init(schema: [UInt8]?, name: [UInt8], place: Range<Int>) { (self.schema, self.name, self.place) = (schema, name, place) }

    /// - Parameter text: Nothing else than the name.
    init?(_ text: Data) {
        guard let table = text.withUnsafeBytes({ bytes in
            var scanner = RowScanner(bytes: bytes, hasStandardStrings: true)
            return scanner.table().flatMap { scanner.isAtEnd() ? $0 : nil }
        }) else { return nil }
        self = table
    }
}

/// `CREATE TABLE public.users (…)`, and the views.
struct CreatedRelation {
    let schema: [UInt8]?
    let name: [UInt8]
    let isView: Bool
    /// After the statement, its name is of a table that was not there before.
    let isNewTable: Bool
    let isForeign: Bool

    init?(_ text: Data) {
        guard let (name, isView, isNewTable, isForeign) = text.withUnsafeBytes({ bytes in
            var scanner = RowScanner(bytes: bytes, hasStandardStrings: true)
            return scanner.created()
        }) else { return nil }
        (schema, self.name, self.isView) = (name.schema, name.name, isView)
        (self.isNewTable, self.isForeign) = (isNewTable, isForeign)
    }
}

enum SearchPath {
    /// The schema of `SET search_path = app, pg_catalog`, which is how `pg_restore` chooses the one of an entry. `nil` for any other statement.
    static func schema(chosenBy text: Data) -> [UInt8]? {
        text.withUnsafeBytes { bytes in
            var scanner = RowScanner(bytes: bytes, hasStandardStrings: true)
            return scanner.searchPath()
        }
    }
}

private struct RowScanner {
    let bytes: UnsafeRawBufferPointer
    let hasStandardStrings: Bool
    private var index = 0

    init(bytes: UnsafeRawBufferPointer, hasStandardStrings: Bool) {
        self.bytes = bytes
        self.hasStandardStrings = hasStandardStrings
    }

    // MARK: Statements

    mutating func copy() -> WrittenName? {
        guard skip("COPY"), let table = table(), columns() else { return nil }
        if skip("WITH") { guard skip("OIDS") else { return nil } }
        return skip("FROM") && skip("STDIN") && isAtEnd() ? table : nil
    }

    mutating func insert() -> WrittenName? {
        guard skip("INSERT"), skip("INTO"), let table = table() else { return nil }
        if skip("DEFAULT") { return skip("VALUES") && isAtEnd() ? table : nil }
        guard columns() else { return nil }
        if skip("OVERRIDING") { guard skip("SYSTEM") || skip("USER"), skip("VALUE") else { return nil } }
        guard skip("VALUES") else { return nil }
        repeat {
            guard skip("(") else { return nil }
            repeat { guard literal() else { return nil } } while skip(",")
            guard skip(")") else { return nil }
        } while skip(",")
        if skip("ON") { guard skip("CONFLICT"), skip("DO"), skip("NOTHING") else { return nil } }
        return isAtEnd() ? table : nil
    }

    mutating func created() -> (WrittenName, isView: Bool, isNewTable: Bool, isForeign: Bool)? {
        guard skip("CREATE") else { return nil }
        let isForeign = skip("FOREIGN")
        while skip("OR") || skip("REPLACE") || skip("UNLOGGED") || skip("MATERIALIZED") || skip("RECURSIVE") || skip("GLOBAL") || skip("LOCAL") {}
        // It is in a schema of its own.
        let isTemporary = skip("TEMPORARY") || skip("TEMP")
        while skip("UNLOGGED") || skip("RECURSIVE") {}
        let isTable = skip("TABLE")
        guard isTable || skip("VIEW") else { return nil }
        // A table can also be called `if`.
        let start = index, canExist = skip("IF") && skip("NOT") && skip("EXISTS")
        if !canExist { index = start }
        // After `U&"…"` or a comment, it is not what it seems.
        guard let table = table(), current.map({ $0 == UInt8(ascii: "(") || Self.isSpace($0) }) ?? true else { return nil }
        return (table, !isTable, isTable && !isTemporary && !canExist, isForeign)
    }

    mutating func searchPath() -> [UInt8]? {
        guard skip("SET"), skip("SEARCH_PATH"), skip("=") || skip("TO"), let schema = name() else { return nil }
        let system = Array("pg_catalog".utf8)
        guard skip(",") else { return schema == system && isAtEnd() ? schema : nil }
        return name() == system && isAtEnd() ? schema : nil
    }

    // MARK: Parts

    mutating func table() -> WrittenName? {
        skipSpace()
        let start = index
        guard let first = name() else { return nil }
        let end = index
        guard skip(".") else { return WrittenName(schema: nil, name: first, place: start..<end) }
        return name().map { WrittenName(schema: first, name: $0, place: start..<index) }
    }

    /// True also without any.
    private mutating func columns() -> Bool {
        guard skip("(") else { return true }
        repeat { guard name() != nil else { return false } } while skip(",")
        return skip(")")
    }

    private mutating func name() -> [UInt8]? {
        skipSpace()
        guard current == UInt8(ascii: "\"") else {
            guard let first = current, Self.isInWord(first), !Self.isDigit(first) else { return nil }
            var name: [UInt8] = []
            while let byte = current, Self.isInWord(byte) {
                // Without quotes, some servers also change the capitals that are not in ASCII. `pg_dump` always quotes them.
                guard byte < 0x80 else { return nil }
                name.append((0x41...0x5A).contains(byte) ? byte | 0x20 : byte)
                index += 1
            }
            return name
        }
        let start = index + 1
        guard skipQuoted(hasEscapes: false), index - 1 > start else { return nil }
        // A doubled quote is one.
        var name: [UInt8] = [], isPair = false
        for byte in bytes[start..<(index - 1)] {
            isPair = byte == UInt8(ascii: "\"") && !isPair
            if !isPair { name.append(byte) }
        }
        return name
    }

    /// A text, bits, a number, `NULL`, `DEFAULT`, `true` or `false`.
    private mutating func literal() -> Bool {
        skipSpace()
        guard let first = current else { return false }
        if first == UInt8(ascii: "'") { return skipQuoted(hasEscapes: !hasStandardStrings) }
        if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "'"), let hasEscapes = [UInt8(ascii: "E"): true, UInt8(ascii: "B"): false][first] {
            index += 1
            return skipQuoted(hasEscapes: hasEscapes || !hasStandardStrings)
        }
        guard Self.isDigit(first) || "+-.".utf8.contains(first) else { return skip("NULL") || skip("DEFAULT") || skip("TRUE") || skip("FALSE") }
        let start = index
        while let byte = current, Self.isDigit(byte) || "+-.eE".utf8.contains(byte) {
            // Two of them start a comment.
            if byte == UInt8(ascii: "-"), index > start, bytes[index - 1] == byte { return false }
            index += 1
        }
        return current.map(Self.isInWord) != true
    }

    /// From the opening quote to the closing one. A doubled one is part of the text.
    private mutating func skipQuoted(hasEscapes: Bool) -> Bool {
        guard let mark = current else { return false }
        index += 1
        while let byte = current {
            index += 1
            if hasEscapes, byte == UInt8(ascii: "\\") {
                index += 1
            } else if byte == mark {
                guard current == mark else { return true }
                index += 1
            }
        }
        return false
    }

    // MARK: Bytes

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func skipSpace() { while let byte = current, Self.isSpace(byte) { index += 1 } }

    /// Skips a mark, or a whole word in any case, if it is the next thing.
    private mutating func skip(_ text: StaticString) -> Bool {
        skipSpace()
        let end = index + text.utf8CodeUnitCount
        guard end <= bytes.count else { return false }
        return text.withUTF8Buffer { word in
            let isWord = Self.isInWord(word[0])
            guard word.indices.allSatisfy({ bytes[index + $0] & (isWord ? 0xDF : 0xFF) == word[$0] }) else { return false }
            guard !isWord || end == bytes.count || !Self.isInWord(bytes[end]) else { return false }
            index = end
            return true
        }
    }

    mutating func isAtEnd() -> Bool {
        while skip(";") {}
        return index == bytes.count
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isInWord(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte >= 0x80 || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$")
    }
}
