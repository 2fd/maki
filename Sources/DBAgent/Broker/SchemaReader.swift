import DBCore

/// `makisql schema`: introspection only, as plain grids.
enum SchemaReader {
    private static let maximumDatabases = 50

    static func read(_ object: String?, from session: any DatabaseSession) async throws -> [ResultSet] {
        let object = try object.map { try reference(to: $0, engine: session.engine) }
        // MySQL can be in none, and there it would find nothing: an empty list says that the server has no tables.
        if session.engine == .mysql, object?.schema == nil, await session.currentDatabase == nil {
            throw DBError.unsupported(noDatabase(among: (try? await session.listDatabases()) ?? []))
        }
        guard let object else { return [objects(try await session.listObjects(schema: nil))] }
        let structure = try await session.describe(object)
        return [columns(structure), indexes(structure), foreignKeys(structure)].compactMap { $0 }
    }

    /// `table`, `schema.table` or the same with quotes. Names keep their case: they usually come from a previous listing.
    static func reference(to text: String, engine: Engine) throws(DBError) -> ObjectRef {
        // Names of collections may have dots.
        guard let dialect = SQLDialect(engine: engine) else { return ObjectRef(name: text, kind: .collection) }
        let quote: Unicode.Scalar = switch dialect {
        case .postgres, .sqlite: "\""
        case .mysql, .bigquery: "`"
        }
        var parts = [String.UnicodeScalarView()]
        var isQuoted = false, previousClosed = false
        for scalar in text.unicodeScalars {
            if scalar == quote {
                // Two quotes in a row inside a quoted name are one quote.
                if previousClosed { parts[parts.count - 1].append(quote) }
                previousClosed = isQuoted
                isQuoted.toggle()
                continue
            }
            previousClosed = false
            if scalar == ".", !isQuoted { parts.append(.init()) } else { parts[parts.count - 1].append(scalar) }
        }
        let names = parts.map { String($0) }
        guard !isQuoted, names.count <= 2, let name = names.last, names.allSatisfy({ !$0.isEmpty }) else {
            // The project is the one of the connection.
            throw .unsupported(dialect == .bigquery ? "Write the object as dataset.table, without the project." : "Write the object as name or schema.name. Quote names that have dots.")
        }
        return ObjectRef(schema: names.count == 2 ? names[0] : nil, name: name)
    }

    private static func noDatabase(among names: [String]) -> String {
        let known = names.prefix(maximumDatabases).map { UntrustedText.singleLine($0, limit: 64) }.joined(separator: ", ")
        let rest = names.count > maximumDatabases ? " and \(names.count - maximumDatabases) more" : ""
        return "This connection has no default database. Choose one with --database" + (known.isEmpty ? "." : ": \(known)\(rest).")
    }

    // MARK: Grids

    private static func objects(_ objects: [ObjectInfo]) -> ResultSet {
        let hasSchemas = objects.contains { $0.ref.schema != nil }
        let schema = hasSchemas ? [ResultColumn(name: "schema", kind: .text)] : []
        return ResultSet(
            columns: schema + [text("name"), text("kind"), ResultColumn(name: "estimated_rows", kind: .integer), text("comment")],
            rows: objects.map { object in
                (hasSchemas ? [value(object.ref.schema)] : [])
                    + [.text(object.ref.name), .text(object.ref.kind.rawValue), object.estimatedRows.map { .int(Int64($0)) } ?? .null, value(object.comment)]
            },
            commandTag: "objects")
    }

    private static func columns(_ structure: ObjectStructure) -> ResultSet {
        ResultSet(
            columns: [text("name"), text("type"), flag("nullable"), text("default"), flag("primary_key"), text("comment")],
            rows: structure.columns.map {
                [.text($0.name), .text($0.typeName), .bool($0.isNullable), value($0.defaultValue), .bool($0.isPrimaryKey), value($0.comment)]
            },
            commandTag: "columns")
    }

    private static func indexes(_ structure: ObjectStructure) -> ResultSet? {
        guard !structure.indexes.isEmpty else { return nil }
        return ResultSet(
            columns: [text("name"), text("columns"), flag("unique"), text("method"), text("predicate")],
            rows: structure.indexes.map { [.text($0.name), list($0.columns), .bool($0.isUnique), value($0.method), value($0.predicate)] },
            commandTag: "indexes")
    }

    private static func foreignKeys(_ structure: ObjectStructure) -> ResultSet? {
        guard !structure.foreignKeys.isEmpty else { return nil }
        return ResultSet(
            columns: [text("name"), text("columns"), text("target"), text("target_columns"), text("on_update"), text("on_delete")],
            rows: structure.foreignKeys.map {
                [.text($0.name), list($0.columns), .text($0.target.qualifiedName), list($0.targetColumns), value($0.onUpdate), value($0.onDelete)]
            },
            commandTag: "foreign keys")
    }

    private static func text(_ name: String) -> ResultColumn { ResultColumn(name: name, kind: .text) }
    private static func flag(_ name: String) -> ResultColumn { ResultColumn(name: name, kind: .boolean) }
    private static func value(_ text: String?) -> DBValue { text.map(DBValue.text) ?? .null }
    private static func list(_ names: [String]) -> DBValue { .text(names.joined(separator: ", ")) }
}
