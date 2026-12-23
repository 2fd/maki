import DBCore
import DBDesign
import DBLanguage
import Foundation

/// What can go at the cursor of a SQL statement.
@MainActor
struct SQLCompletions {
    let catalog: SchemaCatalog
    let dialect: SQLDialect
    let usesCatalog: Bool

    /// A query with more tables than these is not worth the wait.
    private static let maximumTables = 8

    func candidates(in text: String, at cursor: Int) async -> (Range<Int>, String, [CompletionCandidate])? {
        let context = await Self.context(of: text, at: cursor, dialect: dialect)
        guard context.clause != .literal, !Task.isCancelled else { return nil }
        let isQuoted = context.prefixRange.count > context.prefix.utf16.count
        // The end of a number, or of a comment without a statement around it.
        let isAfterWord = context.prefix.isEmpty && !CurrentWord(in: text as NSString, cursor: context.prefixRange.lowerBound).range.isEmpty
        guard !isAfterWord, context.prefix.first?.isNumber != true else { return nil }
        if context.qualifier.isEmpty, let words = Self.wordsAfterName(in: text as NSString, context) {
            return (context.prefixRange, context.prefix, CompletionCandidate.keywords(words, like: context.prefix))
        }
        let all = context.qualifier.isEmpty ? await names(in: context, isQuoted: isQuoted) : await members(of: context, isQuoted: isQuoted)
        return (context.prefixRange, context.prefix, all)
    }

    /// The whole text is read again, so not on the main thread.
    @concurrent
    private static func context(of text: String, at cursor: Int, dialect: SQLDialect) async -> SQLContext {
        SQLContext(text: text, cursor: cursor, dialect: dialect)
    }

    // MARK: Where the user invents a name

    /// After a table or `AS` comes an alias, which nobody can suggest, or one of these keywords. `nil` in any other place.
    ///
    /// Return takes the suggestion, so offering `UNION` to somebody who wrote the alias `u` would break the statement. That is why a
    /// keyword needs some letters first.
    private static func wordsAfterName(in text: NSString, _ context: SQLContext) -> [String]? {
        var end = context.prefixRange.lowerBound
        while end > 0, CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(text.character(at: end - 1)) ?? " ") { end -= 1 }
        guard end > 0 else { return nil }
        let previous = CurrentWord(in: text, cursor: end).text.uppercased()
        let isWritten = context.prefix.isEmpty || context.prefix.count >= 3
        if previous == "AS" { return isWritten ? ["SELECT", "WITH", "VALUES", "MATERIALIZED"] : [] }
        guard context.clause == .from || context.clause == .tableName, !tableIntroducers.contains(previous) else { return nil }
        if joinWords.contains(previous) { return ["JOIN", "OUTER", "LEFT", "RIGHT", "INNER", "FULL", "LATERAL"] }
        // A comma or a parenthesis, and not the quote that ends a name.
        guard !previous.isEmpty || ["\"", "`", ")"].contains(text.substring(with: NSRange(location: end - 1, length: 1))) else { return nil }
        return isWritten ? afterTable : []
    }

    private static let tableIntroducers: Set<String> = ["FROM", "JOIN", "STRAIGHT_JOIN", "INTO", "UPDATE", "TABLE", "VIEW", "TRUNCATE", "DESCRIBE", "ONLY", "LATERAL", "EXISTS", "USING", "IGNORE"]
    private static let joinWords: Set<String> = ["LEFT", "RIGHT", "INNER", "OUTER", "CROSS", "FULL", "NATURAL"]
    private static let afterTable = words("""
        AS JOIN LEFT RIGHT INNER CROSS FULL NATURAL USING WHERE GROUP HAVING WINDOW ORDER LIMIT OFFSET FETCH UNION INTERSECT EXCEPT SET VALUES
        SELECT DEFAULT RETURNING CASCADE RESTRICT TABLESAMPLE FORCE IGNORE PARTITION ADD ALTER DROP RENAME OWNER
        """)

    // MARK: After a dot

    private func members(of context: SQLContext, isQuoted: Bool) async -> [CompletionCandidate] {
        guard usesCatalog, let name = context.qualifier.last else { return [] }
        if context.qualifier.count == 1, let table = context.tables.first(where: { isSame($0.label, name) }) {
            return await columns(of: table).map { column($0, isQuoted: isQuoted) }
        }
        if context.qualifier.count == 1, let schema = catalog.schemas.first(where: { isSame($0, name) }) {
            return await catalog.suggestedObjects(in: schema).map { object($0, isQuoted: isQuoted) }
        }
        // `users.` before there is a `FROM`.
        return await columns(of: name, schema: context.qualifier.dropLast().last).map { column($0, isQuoted: isQuoted) }
    }

    // MARK: Anything else

    private func names(in context: SQLContext, isQuoted: Bool) async -> [CompletionCandidate] {
        var found: [CompletionCandidate] = []
        let language = QueryLanguage.sql(dialect)
        func add(tables weight: Int) {
            found += context.commonTableExpressions.map { CompletionCandidate(item: identifier($0, detail: "WITH", kind: .table, isQuoted: isQuoted), weight: weight) }
            guard usesCatalog else { return }
            found += (catalog.objects.value ?? []).map { object($0, isQuoted: isQuoted, weight: weight) }
            found += catalog.schemas.map { CompletionCandidate(item: identifier($0, detail: "schema", kind: .schema, isQuoted: isQuoted), weight: weight - CompletionCandidate.fitting) }
        }
        switch context.clause {
        case .literal: return []
        case .statement:
            let first = Self.firstWords(dialect)
            found += CompletionCandidate.keywords(first, like: context.prefix, weight: CompletionCandidate.likely)
        case .from, .tableName: add(tables: CompletionCandidate.likely)
        case .limit: break
        case .select, .on, .where, .groupBy, .having, .orderBy, .set, .values, .returning, .insertColumns, .other:
            found += await columnsInScope(of: context, isQuoted: isQuoted)
            if context.clause != .insertColumns {
                found += context.tables.filter { $0.alias != nil || $0.isDerived || context.tables.count > 1 }.map {
                    CompletionCandidate(item: identifier($0.label, detail: $0.isDerived ? "subquery" : $0.name, kind: .table, isQuoted: isQuoted), weight: CompletionCandidate.fitting)
                }
                found += CompletionCandidate.functions(Vocabulary.functions(for: language))
                // Before there is a `FROM`, the name of a table is a way to reach its columns.
                if context.tables.isEmpty { add(tables: 0) }
            }
        }
        // Inside quotes there are only names.
        guard !isQuoted else { return found.filter { $0.item.kind != .function && $0.item.kind != .keyword } }
        return found + CompletionCandidate.keywords(Vocabulary.keywords(for: language), like: context.prefix)
    }

    private func columnsInScope(of context: SQLContext, isQuoted: Bool) async -> [CompletionCandidate] {
        guard usesCatalog else { return [] }
        var all: [(table: SQLContext.Table, column: ColumnInfo)] = []
        for table in context.tables.prefix(Self.maximumTables) { all += await columns(of: table).map { (table, $0) } }
        let isSeveral = context.tables.count > 1
        let repeated = Dictionary(grouping: all) { $0.column.name.lowercased() }.filter { $0.value.count > 1 }
        return all.map { table, info in
            guard isSeveral else { return column(info, isQuoted: isQuoted) }
            // Without its table, the server would refuse a name that two of them have.
            let isAmbiguous = repeated[info.name.lowercased()] != nil && !isQuoted && context.clause != .insertColumns
            return column(info, isQuoted: isQuoted, of: table.label, isQualified: isAmbiguous)
        }
    }

    private func columns(of table: SQLContext.Table) async -> [ColumnInfo] { table.isDerived ? [] : await columns(of: table.name, schema: table.schema) }

    private func columns(of name: String, schema: String?) async -> [ColumnInfo] {
        let known = catalog.objects.value?.first { isSame($0.ref.name, name) && (schema == nil || isSame(schema ?? "", catalog.schema ?? "")) }
        if let known { return await catalog.suggestedColumns(of: known.ref) }
        guard let schema, let real = catalog.schemas.first(where: { isSame($0, schema) }),
              let other = await catalog.suggestedObjects(in: real).first(where: { isSame($0.ref.name, name) }) else { return [] }
        return await catalog.suggestedColumns(of: other.ref)
    }

    // MARK: Items

    private func isSame(_ first: String, _ second: String) -> Bool { first.caseInsensitiveCompare(second) == .orderedSame }

    private func object(_ object: ObjectInfo, isQuoted: Bool, weight: Int = CompletionCandidate.likely) -> CompletionCandidate {
        let isTable = object.ref.kind == .table
        return CompletionCandidate(item: identifier(object.ref.name, detail: isTable ? nil : object.ref.kind.noun, kind: isTable ? .table : .view, isQuoted: isQuoted), weight: weight)
    }

    private func column(_ column: ColumnInfo, isQuoted: Bool, of table: String? = nil, isQualified: Bool = false) -> CompletionCandidate {
        var item = identifier(column.name, detail: [column.typeName, table].compactMap(\.self).joined(separator: " · "), kind: .column, isQuoted: isQuoted)
        if isQualified, let table { item.insertion = "\(name(table)).\(item.insertion)" }
        return CompletionCandidate(item: item, weight: CompletionCandidate.likely)
    }

    private func identifier(_ text: String, detail: String?, kind: EditorCompletion.Kind, isQuoted: Bool) -> EditorCompletion {
        EditorCompletion(text, insertion: isQuoted ? dialect.quotedIdentifier(text) : name(text), detail: detail, kind: kind)
    }

    private func name(_ text: String) -> String { needsQuotes(text) ? dialect.quotedIdentifier(text) : text }

    private func needsQuotes(_ name: String) -> Bool {
        let extra: (Unicode.Scalar) -> Bool
        switch dialect {
        // It reads a name without quotes in lowercase.
        case .postgres: extra = { _ in false }
        case .mysql: extra = { ("A"..."Z").contains($0) || $0 == "$" }
        // The reserved words of these are not in the list, and quotes that are not needed do no harm.
        case .sqlite, .bigquery: return true
        }
        let isPlain = name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == "_" || ("0"..."9").contains($0) || extra($0) }
        return !isPlain || name.isEmpty || name.first?.isNumber == true || Self.reserved.contains(name.uppercased())
    }

    private static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    private static func firstWords(_ dialect: SQLDialect) -> [String] {
        let common = words("SELECT WITH INSERT UPDATE DELETE CREATE ALTER DROP"), server = words("TRUNCATE EXPLAIN SHOW BEGIN COMMIT ROLLBACK SET CALL")
        return switch dialect {
        case .postgres: common + server + ["VACUUM", "ANALYZE"]
        case .mysql: common + server + ["DESCRIBE", "USE", "REPLACE"]
        case .sqlite: common + words("EXPLAIN PRAGMA REPLACE VALUES BEGIN COMMIT ROLLBACK VACUUM ANALYZE")
        case .bigquery: common + words("MERGE TRUNCATE DECLARE SET CALL BEGIN COMMIT ROLLBACK EXPORT")
        }
    }

    /// The names that PostgreSQL or MySQL do not accept without quotes. Quotes that are not needed do no harm.
    private static let reserved = Set(words("""
        ALL ALTER ANALYZE AND ANY ARRAY AS ASC BETWEEN BOTH BY CALL CASE CAST CHANGE CHECK COLLATE COLUMN CONDITION CONSTRAINT CONVERT CREATE CROSS
        CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER CURSOR DATABASE DATABASES DEFAULT DELETE DESC DESCRIBE DISTINCT DIV DROP EACH ELSE
        END EXCEPT EXISTS EXPLAIN FALSE FETCH FOR FORCE FOREIGN FROM FULL FUNCTION GRANT GROUP GROUPS HAVING IF IGNORE ILIKE IN INDEX INNER INSERT
        INTERSECT INTERVAL INTO IS JOIN KEY KEYS KILL LATERAL LEADING LEAVE LEFT LIKE LIMIT LINES LOAD LOCK LOOP MATCH MOD NATURAL NOT NULL OFFSET
        ON ONLY OPTION OR ORDER OUT OUTER OVER PARTITION PRIMARY PROCEDURE RANGE RANK READ REFERENCES RELEASE RENAME REPEAT REPLACE REQUIRE RESTRICT
        RETURN RETURNING REVOKE RIGHT ROW ROWS SCHEMA SELECT SESSION_USER SET SHOW SIGNAL SOME SYSTEM TABLE THEN TO TRAILING TRIGGER TRUE UNDO UNION
        UNIQUE UNLOCK UPDATE USAGE USE USER USING VALUES VARYING WHEN WHERE WHILE WINDOW WITH WRITE XOR
        """))
}
